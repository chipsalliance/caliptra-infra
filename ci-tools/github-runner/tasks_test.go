// Licensed under the Apache-2.0 license

package runner

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	cloudtasks "cloud.google.com/go/cloudtasks/apiv2"
	"cloud.google.com/go/cloudtasks/apiv2/cloudtaskspb"
	"github.com/google/go-github/v53/github"
	"google.golang.org/api/googleapi"
	"google.golang.org/api/option"
)

func TestBuildCreateTaskRequest(t *testing.T) {
	cfg := taskQueueConfig{
		region:           "us-central1",
		queue:            "runner-launch-queue",
		workerURL:        "https://runner-launch-worker-xyz.a.run.app",
		workerSA:         "vm-creator@caliptra-github-ci.iam.gserviceaccount.com",
		dispatchDeadline: 330 * time.Second,
	}
	task := LaunchTask{
		JobID:          143542098466,
		JobName:        "revision_2_1 / build_firmware_fpga (2.1, 0)",
		RepoOwner:      "chipsalliance",
		RepoName:       "caliptra-mcu-sw",
		InstallationID: 40993215,
		Labels:         []string{"e2-standard-8-big-disk"},
	}

	req, err := buildCreateTaskRequest(cfg, "caliptra-github-ci", task)
	if err != nil {
		t.Fatalf("buildCreateTaskRequest returned unexpected error: %v", err)
	}

	wantParent := "projects/caliptra-github-ci/locations/us-central1/queues/runner-launch-queue"
	if req.GetParent() != wantParent {
		t.Fatalf("Parent = %q, want %q", req.GetParent(), wantParent)
	}
	wantTaskID := taskIDForJob(task.JobID)
	if !strings.HasSuffix(wantTaskID, "-job-143542098466") {
		t.Fatalf("taskIDForJob = %q, expected hashed prefix with -job-143542098466 suffix", wantTaskID)
	}
	wantName := wantParent + "/tasks/" + wantTaskID
	if req.GetTask().GetName() != wantName {
		t.Fatalf("Task.Name = %q, want %q", req.GetTask().GetName(), wantName)
	}
	if req.GetTask().GetDispatchDeadline().AsDuration() != 330*time.Second {
		t.Fatalf("DispatchDeadline = %v, want %v", req.GetTask().GetDispatchDeadline().AsDuration(), 330*time.Second)
	}

	httpReq := req.GetTask().GetHttpRequest()
	if httpReq == nil {
		t.Fatal("expected HttpRequest to be set")
	}
	if httpReq.GetHttpMethod() != cloudtaskspb.HttpMethod_POST {
		t.Fatalf("HttpMethod = %v, want POST", httpReq.GetHttpMethod())
	}
	if httpReq.GetUrl() != cfg.workerURL {
		t.Fatalf("Url = %q, want %q", httpReq.GetUrl(), cfg.workerURL)
	}
	if httpReq.GetHeaders()["Content-Type"] != "application/json" {
		t.Fatalf("Content-Type = %q, want application/json", httpReq.GetHeaders()["Content-Type"])
	}
	oidc := httpReq.GetOidcToken()
	if oidc == nil {
		t.Fatal("expected OidcToken to be set")
	}
	if oidc.GetServiceAccountEmail() != cfg.workerSA {
		t.Fatalf("OidcToken.ServiceAccountEmail = %q, want %q", oidc.GetServiceAccountEmail(), cfg.workerSA)
	}
	if oidc.GetAudience() != cfg.workerURL {
		t.Fatalf("OidcToken.Audience = %q, want %q", oidc.GetAudience(), cfg.workerURL)
	}

	var decoded LaunchTask
	if err := json.Unmarshal(httpReq.GetBody(), &decoded); err != nil {
		t.Fatalf("failed to unmarshal body: %v", err)
	}
	if !reflect.DeepEqual(decoded, task) {
		t.Fatalf("decoded task = %+v, want %+v", decoded, task)
	}
}

func TestBuildCreateTaskRequestWithoutJobID(t *testing.T) {
	cfg := taskQueueConfig{
		region:    "us-central1",
		queue:     "runner-launch-queue",
		workerURL: "https://worker.example",
		workerSA:  "sa@example.iam.gserviceaccount.com",
	}
	req, err := buildCreateTaskRequest(cfg, "proj", LaunchTask{
		InstallationID: 1,
		Labels:         []string{"e2-standard-4"},
	})
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if req.GetTask().GetName() != "" {
		t.Fatalf("expected empty Task.Name when JobID == 0, got %q", req.GetTask().GetName())
	}
	if req.GetTask().GetDispatchDeadline().AsDuration() != defaultWorkerDispatchDeadline {
		t.Fatalf("DispatchDeadline = %v, want default %v", req.GetTask().GetDispatchDeadline().AsDuration(), defaultWorkerDispatchDeadline)
	}
}

func TestReadTaskQueueConfig(t *testing.T) {
	t.Run("valid with default deadline", func(t *testing.T) {
		t.Setenv("GCP_REGION", "us-central1")
		t.Setenv("RUNNER_LAUNCH_QUEUE", "runner-launch-queue")
		t.Setenv("RUNNER_WORKER_URL", "https://worker.example")
		t.Setenv("RUNNER_WORKER_SA", "vm-creator@proj.iam.gserviceaccount.com")
		t.Setenv("RUNNER_WORKER_DISPATCH_DEADLINE_SECONDS", "")

		cfg, err := readTaskQueueConfig()
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if cfg.dispatchDeadline != defaultWorkerDispatchDeadline {
			t.Fatalf("dispatchDeadline = %v, want %v", cfg.dispatchDeadline, defaultWorkerDispatchDeadline)
		}
	})

	t.Run("valid with custom deadline", func(t *testing.T) {
		t.Setenv("GCP_REGION", "us-central1")
		t.Setenv("RUNNER_LAUNCH_QUEUE", "runner-launch-queue")
		t.Setenv("RUNNER_WORKER_URL", "https://worker.example")
		t.Setenv("RUNNER_WORKER_SA", "vm-creator@proj.iam.gserviceaccount.com")
		t.Setenv("RUNNER_WORKER_DISPATCH_DEADLINE_SECONDS", "420")

		cfg, err := readTaskQueueConfig()
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if cfg.dispatchDeadline != 420*time.Second {
			t.Fatalf("dispatchDeadline = %v, want 420s", cfg.dispatchDeadline)
		}
	})

	t.Run("invalid deadline", func(t *testing.T) {
		t.Setenv("GCP_REGION", "us-central1")
		t.Setenv("RUNNER_LAUNCH_QUEUE", "runner-launch-queue")
		t.Setenv("RUNNER_WORKER_URL", "https://worker.example")
		t.Setenv("RUNNER_WORKER_SA", "vm-creator@proj.iam.gserviceaccount.com")
		t.Setenv("RUNNER_WORKER_DISPATCH_DEADLINE_SECONDS", "0")

		if _, err := readTaskQueueConfig(); err == nil {
			t.Fatal("expected error for zero deadline, got nil")
		}
	})

	for _, missing := range []string{"GCP_REGION", "RUNNER_LAUNCH_QUEUE", "RUNNER_WORKER_URL", "RUNNER_WORKER_SA"} {
		t.Run("missing "+missing, func(t *testing.T) {
			t.Setenv("GCP_REGION", "us-central1")
			t.Setenv("RUNNER_LAUNCH_QUEUE", "runner-launch-queue")
			t.Setenv("RUNNER_WORKER_URL", "https://worker.example")
			t.Setenv("RUNNER_WORKER_SA", "vm-creator@proj.iam.gserviceaccount.com")
			t.Setenv(missing, "")

			if _, err := readTaskQueueConfig(); err == nil {
				t.Fatalf("expected error when %s is missing, got nil", missing)
			}
		})
	}
}

func TestIsAlreadyExists(t *testing.T) {
	tests := []struct {
		name string
		err  error
		want bool
	}{
		{
			name: "nil",
			err:  nil,
			want: false,
		},
		{
			name: "googleapi 409 ALREADY_EXISTS",
			err:  &googleapi.Error{Code: http.StatusConflict, Body: `{"error":{"code":409,"status":"ALREADY_EXISTS"}}`},
			want: true,
		},
		{
			name: "wrapped googleapi 409 ALREADY_EXISTS",
			err:  fmt.Errorf("rest call: %w", &googleapi.Error{Code: http.StatusConflict, Body: `{"error":{"code":409,"status":"ALREADY_EXISTS"}}`}),
			want: true,
		},
		{
			name: "googleapi 409 ABORTED is not AlreadyExists",
			err:  &googleapi.Error{Code: http.StatusConflict, Body: `{"error":{"code":409,"status":"ABORTED"}}`},
			want: false,
		},
		{
			name: "googleapi 503",
			err:  &googleapi.Error{Code: http.StatusServiceUnavailable},
			want: false,
		},
		{
			name: "generic error",
			err:  errors.New("boom"),
			want: false,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if got := isAlreadyExists(tc.err); got != tc.want {
				t.Fatalf("isAlreadyExists(%v) = %v, want %v", tc.err, got, tc.want)
			}
		})
	}
}

func TestEnqueueLaunchTaskWithRESTClient(t *testing.T) {
	cfg := taskQueueConfig{
		region:           "us-central1",
		queue:            "runner-launch-queue",
		workerURL:        "https://runner-launch-worker.example",
		workerSA:         "vm-creator@proj.iam.gserviceaccount.com",
		dispatchDeadline: 330 * time.Second,
	}
	task := LaunchTask{
		JobID:          143542098466,
		JobName:        "build_firmware_fpga",
		RepoOwner:      "chipsalliance",
		RepoName:       "caliptra-mcu-sw",
		InstallationID: 40993215,
		Labels:         []string{"e2-standard-8-big-disk"},
	}
	wantPath := "/v2/projects/proj/locations/us-central1/queues/runner-launch-queue/tasks"

	newRESTClient := func(t *testing.T, srv *httptest.Server) *cloudtasks.Client {
		t.Helper()
		c, err := cloudtasks.NewRESTClient(
			context.Background(),
			option.WithEndpoint(srv.URL),
			option.WithoutAuthentication(),
			option.WithHTTPClient(srv.Client()),
		)
		if err != nil {
			t.Fatalf("NewRESTClient: %v", err)
		}
		t.Cleanup(func() { _ = c.Close() })
		return c
	}

	t.Run("200 creates task", func(t *testing.T) {
		var gotPath string
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			gotPath = r.URL.Path
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"name":"projects/proj/locations/us-central1/queues/runner-launch-queue/tasks/t1"}`))
		}))
		defer srv.Close()

		if err := enqueueLaunchTaskWithClient(context.Background(), newRESTClient(t, srv), cfg, "proj", task); err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if gotPath != wantPath {
			t.Fatalf("path = %q, want %q", gotPath, wantPath)
		}
	})

	t.Run("409 ALREADY_EXISTS treated as idempotent duplicate", func(t *testing.T) {
		var attempts atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			attempts.Add(1)
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusConflict)
			_, _ = w.Write([]byte(`{"error":{"code":409,"message":"Requested entity already exists","status":"ALREADY_EXISTS"}}`))
		}))
		defer srv.Close()

		if err := enqueueLaunchTaskWithClient(context.Background(), newRESTClient(t, srv), cfg, "proj", task); err != nil {
			t.Fatalf("expected nil for 409 ALREADY_EXISTS, got: %v", err)
		}
		if attempts.Load() != 1 {
			t.Fatalf("attempts = %d, want 1", attempts.Load())
		}
	})

	t.Run("409 ABORTED returns error", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusConflict)
			_, _ = w.Write([]byte(`{"error":{"code":409,"message":"Aborted","status":"ABORTED"}}`))
		}))
		defer srv.Close()

		if err := enqueueLaunchTaskWithClient(context.Background(), newRESTClient(t, srv), cfg, "proj", task); err == nil {
			t.Fatal("expected error for 409 ABORTED, got nil")
		}
	})

	t.Run("retries transient 503s and succeeds", func(t *testing.T) {
		var attempts atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			n := attempts.Add(1)
			w.Header().Set("Content-Type", "application/json")
			if n <= 2 {
				w.WriteHeader(http.StatusServiceUnavailable)
				_, _ = w.Write([]byte(`{"error":{"code":503,"message":"unavailable","status":"UNAVAILABLE"}}`))
				return
			}
			_, _ = w.Write([]byte(`{"name":"projects/proj/locations/us-central1/queues/runner-launch-queue/tasks/t1"}`))
		}))
		defer srv.Close()

		if err := enqueueLaunchTaskWithClient(context.Background(), newRESTClient(t, srv), cfg, "proj", task); err != nil {
			t.Fatalf("expected retry to succeed, got: %v", err)
		}
		if attempts.Load() != 3 {
			t.Fatalf("attempts = %d, want 3", attempts.Load())
		}
	})
}

func TestIsJobCancelledWithoutRunner(t *testing.T) {
	strPtr := func(s string) *string { return &s }
	int64Ptr := func(v int64) *int64 { return &v }

	tests := []struct {
		name string
		job  *github.WorkflowJob
		want bool
	}{
		{
			name: "queued job",
			job:  &github.WorkflowJob{Status: strPtr("queued")},
			want: false,
		},
		{
			name: "in_progress job picked up by another runner (preserve FIFO supply)",
			job:  &github.WorkflowJob{Status: strPtr("in_progress"), RunnerID: int64Ptr(42)},
			want: false,
		},
		{
			name: "completed job that ran on a runner (preserve FIFO supply)",
			job:  &github.WorkflowJob{Status: strPtr("completed"), Conclusion: strPtr("success"), RunnerID: int64Ptr(42)},
			want: false,
		},
		{
			name: "completed job cancelled while running on a runner",
			job:  &github.WorkflowJob{Status: strPtr("completed"), Conclusion: strPtr("cancelled"), RunnerID: int64Ptr(42)},
			want: false,
		},
		{
			name: "cancelled while queued (no runner ever assigned)",
			job:  &github.WorkflowJob{Status: strPtr("completed"), Conclusion: strPtr("cancelled")},
			want: true,
		},
		{
			name: "skipped while queued (no runner ever assigned)",
			job:  &github.WorkflowJob{Status: strPtr("completed"), Conclusion: strPtr("skipped"), RunnerID: int64Ptr(0)},
			want: true,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if got := isJobCancelledWithoutRunner(tc.job); got != tc.want {
				t.Fatalf("isJobCancelledWithoutRunner = %v, want %v", got, tc.want)
			}
		})
	}
}

func TestShouldDropCancelledJob(t *testing.T) {
	task := LaunchTask{
		JobID:     999,
		JobName:   "build",
		RepoOwner: "chipsalliance",
		RepoName:  "caliptra-mcu-sw",
	}

	tests := []struct {
		name       string
		statusCode int
		body       string
		wantDrop   bool
		wantErr    bool
	}{
		{
			name:       "queued job proceeds",
			statusCode: http.StatusOK,
			body:       `{"id":999,"status":"queued"}`,
			wantDrop:   false,
		},
		{
			name:       "cancelled without runner drops",
			statusCode: http.StatusOK,
			body:       `{"id":999,"status":"completed","conclusion":"cancelled"}`,
			wantDrop:   true,
		},
		{
			name:       "completed with runner proceeds (FIFO supply)",
			statusCode: http.StatusOK,
			body:       `{"id":999,"status":"completed","conclusion":"success","runner_id":77}`,
			wantDrop:   false,
		},
		{
			name:       "404 deleted run drops",
			statusCode: http.StatusNotFound,
			body:       `{"message":"Not Found"}`,
			wantDrop:   true,
		},
		{
			name:       "502 transient error retries",
			statusCode: http.StatusBadGateway,
			body:       `{"message":"Bad Gateway"}`,
			wantErr:    true,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path != "/repos/chipsalliance/caliptra-mcu-sw/actions/jobs/999" {
					t.Errorf("unexpected path %q", r.URL.Path)
				}
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(tc.statusCode)
				_, _ = w.Write([]byte(tc.body))
			}))
			defer srv.Close()

			client := github.NewClient(srv.Client())
			u, _ := url.Parse(srv.URL + "/")
			client.BaseURL = u

			dropped, err := shouldDropCancelledJob(context.Background(), client, task)
			if tc.wantErr {
				if err == nil {
					t.Fatal("expected error, got nil")
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if dropped != tc.wantDrop {
				t.Fatalf("dropped = %v, want %v", dropped, tc.wantDrop)
			}
		})
	}
}

func TestServeLaunchWorker(t *testing.T) {
	validTask := LaunchTask{
		JobID:          12345,
		JobName:        "build_firmware_fpga",
		RepoOwner:      "chipsalliance",
		RepoName:       "caliptra-mcu-sw",
		InstallationID: 40993215,
		Labels:         []string{"e2-standard-8-big-disk"},
	}
	validBody, _ := json.Marshal(validTask)

	t.Run("non-POST rejected with 400", func(t *testing.T) {
		req := httptest.NewRequest(http.MethodGet, "/", nil)
		rec := httptest.NewRecorder()
		serveLaunchWorker(rec, req, launchWorkerDeps{})
		if rec.Code != http.StatusBadRequest {
			t.Fatalf("status = %d, want 400", rec.Code)
		}
	})

	t.Run("malformed JSON acked with 200 to stop retries", func(t *testing.T) {
		launched := false
		req := httptest.NewRequest(http.MethodPost, "/", bytes.NewBufferString("{bad"))
		rec := httptest.NewRecorder()
		serveLaunchWorker(rec, req, launchWorkerDeps{
			launch: func(context.Context, LaunchTask) error {
				launched = true
				return nil
			},
		})
		if rec.Code != http.StatusOK {
			t.Fatalf("status = %d, want 200", rec.Code)
		}
		if launched {
			t.Fatal("launch should not be called for malformed JSON")
		}
	})

	t.Run("missing labels acked with 200 to stop retries", func(t *testing.T) {
		body, _ := json.Marshal(LaunchTask{
			JobID:          1,
			InstallationID: 40993215,
		})
		launched := false
		req := httptest.NewRequest(http.MethodPost, "/", bytes.NewReader(body))
		rec := httptest.NewRecorder()
		serveLaunchWorker(rec, req, launchWorkerDeps{
			launch: func(context.Context, LaunchTask) error {
				launched = true
				return nil
			},
		})
		if rec.Code != http.StatusOK {
			t.Fatalf("status = %d, want 200", rec.Code)
		}
		if launched {
			t.Fatal("launch should not be called when labels are missing")
		}
	})

	t.Run("missing installation_id acked with 200 to stop retries", func(t *testing.T) {
		body, _ := json.Marshal(LaunchTask{
			JobID:  1,
			Labels: []string{"e2-standard-8-big-disk"},
		})
		launched := false
		req := httptest.NewRequest(http.MethodPost, "/", bytes.NewReader(body))
		rec := httptest.NewRecorder()
		serveLaunchWorker(rec, req, launchWorkerDeps{
			launch: func(context.Context, LaunchTask) error {
				launched = true
				return nil
			},
		})
		if rec.Code != http.StatusOK {
			t.Fatalf("status = %d, want 200", rec.Code)
		}
		if launched {
			t.Fatal("launch should not be called when installation_id is 0")
		}
	})

	t.Run("invalid machine label acked with 200 to stop retries", func(t *testing.T) {
		body, _ := json.Marshal(LaunchTask{
			JobID:          1,
			InstallationID: 40993215,
			Labels:         []string{"ubuntu-latest"},
		})
		launched := false
		req := httptest.NewRequest(http.MethodPost, "/", bytes.NewReader(body))
		rec := httptest.NewRecorder()
		serveLaunchWorker(rec, req, launchWorkerDeps{
			launch: func(context.Context, LaunchTask) error {
				launched = true
				return nil
			},
		})
		if rec.Code != http.StatusOK {
			t.Fatalf("status = %d, want 200", rec.Code)
		}
		if launched {
			t.Fatal("launch should not be called for invalid label")
		}
	})

	t.Run("initial attempt (retry=0) skips cancellation check", func(t *testing.T) {
		checked := false
		launched := false
		req := httptest.NewRequest(http.MethodPost, "/", bytes.NewReader(validBody))
		req.Header.Set("X-CloudTasks-TaskRetryCount", "0")
		rec := httptest.NewRecorder()
		serveLaunchWorker(rec, req, launchWorkerDeps{
			checkCancelled: func(context.Context, LaunchTask) (bool, error) {
				checked = true
				return true, nil
			},
			launch: func(context.Context, LaunchTask) error {
				launched = true
				return nil
			},
		})
		if rec.Code != http.StatusOK {
			t.Fatalf("status = %d, want 200", rec.Code)
		}
		if checked {
			t.Fatal("checkCancelled should not be called on initial attempt (retry=0)")
		}
		if !launched {
			t.Fatal("launch should be called on initial attempt")
		}
	})

	t.Run("cancelled job without runner dropped with 200 on retry", func(t *testing.T) {
		launched := false
		req := httptest.NewRequest(http.MethodPost, "/", bytes.NewReader(validBody))
		req.Header.Set("X-CloudTasks-TaskRetryCount", "1")
		rec := httptest.NewRecorder()
		serveLaunchWorker(rec, req, launchWorkerDeps{
			checkCancelled: func(context.Context, LaunchTask) (bool, error) {
				return true, nil
			},
			launch: func(context.Context, LaunchTask) error {
				launched = true
				return nil
			},
		})
		if rec.Code != http.StatusOK {
			t.Fatalf("status = %d, want 200", rec.Code)
		}
		if launched {
			t.Fatal("launch should not be called when job was cancelled without a runner")
		}
	})

	t.Run("transient job status error returns 500 for retry", func(t *testing.T) {
		launched := false
		req := httptest.NewRequest(http.MethodPost, "/", bytes.NewReader(validBody))
		req.Header.Set("X-CloudTasks-TaskRetryCount", "1")
		rec := httptest.NewRecorder()
		serveLaunchWorker(rec, req, launchWorkerDeps{
			checkCancelled: func(context.Context, LaunchTask) (bool, error) {
				return false, errors.New("github 502")
			},
			launch: func(context.Context, LaunchTask) error {
				launched = true
				return nil
			},
		})
		if rec.Code != http.StatusInternalServerError {
			t.Fatalf("status = %d, want 500", rec.Code)
		}
		if launched {
			t.Fatal("launch should not be called when status check fails")
		}
	})

	t.Run("launch failure returns 500 for Cloud Tasks retry", func(t *testing.T) {
		req := httptest.NewRequest(http.MethodPost, "/", bytes.NewReader(validBody))
		req.Header.Set("X-CloudTasks-TaskRetryCount", "3")
		rec := httptest.NewRecorder()
		serveLaunchWorker(rec, req, launchWorkerDeps{
			checkCancelled: func(context.Context, LaunchTask) (bool, error) {
				return false, nil
			},
			launch: func(context.Context, LaunchTask) error {
				return errors.New("ZONE_RESOURCE_POOL_EXHAUSTED")
			},
		})
		if rec.Code != http.StatusInternalServerError {
			t.Fatalf("status = %d, want 500", rec.Code)
		}
	})

	t.Run("launch success returns 200", func(t *testing.T) {
		var gotTask LaunchTask
		req := httptest.NewRequest(http.MethodPost, "/", bytes.NewReader(validBody))
		rec := httptest.NewRecorder()
		serveLaunchWorker(rec, req, launchWorkerDeps{
			checkCancelled: func(context.Context, LaunchTask) (bool, error) {
				return false, nil
			},
			launch: func(_ context.Context, task LaunchTask) error {
				gotTask = task
				return nil
			},
		})
		if rec.Code != http.StatusOK {
			t.Fatalf("status = %d, want 200", rec.Code)
		}
		if !reflect.DeepEqual(gotTask, validTask) {
			t.Fatalf("launched task = %+v, want %+v", gotTask, validTask)
		}
	})
}
