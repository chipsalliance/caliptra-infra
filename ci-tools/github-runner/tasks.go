// Licensed under the Apache-2.0 license

package runner

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	cloudtasks "cloud.google.com/go/cloudtasks/apiv2"
	"cloud.google.com/go/cloudtasks/apiv2/cloudtaskspb"
	"github.com/google/go-github/v53/github"
	"github.com/googleapis/gax-go/v2"
	"google.golang.org/api/googleapi"
	"google.golang.org/protobuf/types/known/durationpb"
)

// defaultWorkerDispatchDeadline must remain strictly greater than
// runner_launch_worker's timeout_seconds in deployments/main.tf (300s) so
// Cloud Tasks does not retry an attempt while the worker is still running.
// Terraform overrides this via RUNNER_WORKER_DISPATCH_DEADLINE_SECONDS.
const defaultWorkerDispatchDeadline = 330 * time.Second

// enqueueTimeout bounds client-side Cloud Tasks retries inside GitHub's 10s
// webhook delivery timeout.
const enqueueTimeout = 8 * time.Second

// LaunchTask is the JSON payload enqueued in Cloud Tasks for RunnerLaunchWorker.
type LaunchTask struct {
	JobID          int64    `json:"job_id"`
	JobName        string   `json:"job_name"`
	RepoOwner      string   `json:"repo_owner"`
	RepoName       string   `json:"repo_name"`
	InstallationID int64    `json:"installation_id"`
	Labels         []string `json:"labels"`
}

type taskQueueConfig struct {
	region           string
	queue            string
	workerURL        string
	workerSA         string
	dispatchDeadline time.Duration
}

func readTaskQueueConfig() (taskQueueConfig, error) {
	cfg := taskQueueConfig{
		region:           os.Getenv("GCP_REGION"),
		queue:            os.Getenv("RUNNER_LAUNCH_QUEUE"),
		workerURL:        os.Getenv("RUNNER_WORKER_URL"),
		workerSA:         os.Getenv("RUNNER_WORKER_SA"),
		dispatchDeadline: defaultWorkerDispatchDeadline,
	}
	if cfg.region == "" {
		return cfg, fmt.Errorf("environment variable GCP_REGION not set")
	}
	if cfg.queue == "" {
		return cfg, fmt.Errorf("environment variable RUNNER_LAUNCH_QUEUE not set")
	}
	if cfg.workerURL == "" {
		return cfg, fmt.Errorf("environment variable RUNNER_WORKER_URL not set")
	}
	if cfg.workerSA == "" {
		return cfg, fmt.Errorf("environment variable RUNNER_WORKER_SA not set")
	}
	if raw := os.Getenv("RUNNER_WORKER_DISPATCH_DEADLINE_SECONDS"); raw != "" {
		secs, err := strconv.Atoi(raw)
		if err != nil || secs <= 0 {
			return cfg, fmt.Errorf("invalid RUNNER_WORKER_DISPATCH_DEADLINE_SECONDS %q", raw)
		}
		cfg.dispatchDeadline = time.Duration(secs) * time.Second
	}
	return cfg, nil
}

// taskIDForJob builds a deterministic Cloud Tasks ID for a GitHub job with a
// short hash prefix to avoid sequential task-name hotspotting.
func taskIDForJob(jobID int64) string {
	raw := fmt.Sprintf("job-%d", jobID)
	sum := sha256.Sum256([]byte(raw))
	return fmt.Sprintf("%x-%s", sum[:4], raw)
}

func buildCreateTaskRequest(cfg taskQueueConfig, project string, task LaunchTask) (*cloudtaskspb.CreateTaskRequest, error) {
	body, err := json.Marshal(task)
	if err != nil {
		return nil, fmt.Errorf("failed to marshal launch task: %w", err)
	}

	deadline := cfg.dispatchDeadline
	if deadline <= 0 {
		deadline = defaultWorkerDispatchDeadline
	}

	parent := fmt.Sprintf("projects/%s/locations/%s/queues/%s", project, cfg.region, cfg.queue)
	t := &cloudtaskspb.Task{
		DispatchDeadline: durationpb.New(deadline),
		MessageType: &cloudtaskspb.Task_HttpRequest{
			HttpRequest: &cloudtaskspb.HttpRequest{
				HttpMethod: cloudtaskspb.HttpMethod_POST,
				Url:        cfg.workerURL,
				Headers: map[string]string{
					"Content-Type": "application/json",
				},
				Body: body,
				AuthorizationHeader: &cloudtaskspb.HttpRequest_OidcToken{
					OidcToken: &cloudtaskspb.OidcToken{
						ServiceAccountEmail: cfg.workerSA,
						Audience:            cfg.workerURL,
					},
				},
			},
		},
	}
	if task.JobID != 0 {
		t.Name = fmt.Sprintf("%s/tasks/%s", parent, taskIDForJob(task.JobID))
	}

	return &cloudtaskspb.CreateTaskRequest{
		Parent: parent,
		Task:   t,
	}, nil
}

// isAlreadyExists reports whether a Cloud Tasks REST CreateTask error indicates
// a duplicate task name.
//
// Note: with cloudtasks.NewRESTClient, gax maps HTTP 409 to codes.Aborted rather
// than codes.AlreadyExists, so we inspect the underlying googleapi.Error directly
// and verify ALREADY_EXISTS in the response body to distinguish duplicates from
// HTTP 409 ABORTED errors.
func isAlreadyExists(err error) bool {
	if err == nil {
		return false
	}
	var gerr *googleapi.Error
	if errors.As(err, &gerr) && gerr.Code == http.StatusConflict && strings.Contains(gerr.Body, "ALREADY_EXISTS") {
		return true
	}
	return false
}

var (
	cloudTasksClientMu sync.Mutex
	cloudTasksClient   *cloudtasks.Client
)

func getCloudTasksClient(ctx context.Context) (*cloudtasks.Client, error) {
	cloudTasksClientMu.Lock()
	defer cloudTasksClientMu.Unlock()
	if cloudTasksClient != nil {
		return cloudTasksClient, nil
	}
	c, err := cloudtasks.NewRESTClient(ctx)
	if err != nil {
		return nil, fmt.Errorf("failed to create Cloud Tasks client: %w", err)
	}
	cloudTasksClient = c
	return cloudTasksClient, nil
}

func enqueueLaunchTaskWithClient(ctx context.Context, client *cloudtasks.Client, cfg taskQueueConfig, project string, task LaunchTask) error {
	req, err := buildCreateTaskRequest(cfg, project, task)
	if err != nil {
		return err
	}

	callCtx, cancel := context.WithTimeout(ctx, enqueueTimeout)
	defer cancel()

	// Named tasks are idempotent, so transient Cloud Tasks errors can be safely
	// retried within GitHub's 10s webhook timeout.
	created, err := client.CreateTask(callCtx, req, gax.WithRetry(func() gax.Retryer {
		return gax.OnHTTPCodes(
			gax.Backoff{
				Initial:    100 * time.Millisecond,
				Max:        2 * time.Second,
				Multiplier: 2,
			},
			http.StatusTooManyRequests,
			http.StatusInternalServerError,
			http.StatusBadGateway,
			http.StatusServiceUnavailable,
			http.StatusGatewayTimeout,
		)
	}))
	if err != nil {
		if isAlreadyExists(err) {
			log.Printf("Launch task for job %d (%q) already exists; skipping duplicate enqueue\n", task.JobID, task.JobName)
			return nil
		}
		return fmt.Errorf("failed to enqueue launch task for job %d: %w", task.JobID, err)
	}
	log.Printf("Enqueued launch task %s for job %d (%q)\n", created.GetName(), task.JobID, task.JobName)
	return nil
}

// EnqueueLaunchTask submits a LaunchTask to Cloud Tasks so RunnerLaunchWorker
// can provision the VM asynchronously with automatic retries on transient failures.
func EnqueueLaunchTask(ctx context.Context, task LaunchTask) error {
	cfg, err := readTaskQueueConfig()
	if err != nil {
		return err
	}
	client, err := getCloudTasksClient(ctx)
	if err != nil {
		return err
	}
	return enqueueLaunchTaskWithClient(ctx, client, cfg, gcpProject, task)
}

// isJobCancelledWithoutRunner reports whether a workflow job completed without
// ever being picked up by a runner (for example, cancelled or skipped while queued).
//
// If a job is already in_progress or completed WITH a runner (RunnerID != 0),
// this intentionally returns false: GitHub assigns ephemeral runners FIFO across
// matching labels, so another job's VM may have picked up this job while this
// task was retrying. Launching a VM keeps runner supply equal to non-cancelled
// demand so later queued jobs are not stranded.
func isJobCancelledWithoutRunner(job *github.WorkflowJob) bool {
	return job.GetStatus() == "completed" && job.GetRunnerID() == 0
}

func shouldDropCancelledJob(ctx context.Context, client *github.Client, task LaunchTask) (bool, error) {
	if task.RepoOwner == "" || task.RepoName == "" || task.JobID == 0 {
		return false, nil
	}
	job, resp, err := client.Actions.GetWorkflowJobByID(ctx, task.RepoOwner, task.RepoName, task.JobID)
	if err != nil {
		if resp != nil && resp.StatusCode == http.StatusNotFound {
			log.Printf("Job %d (%q) in %s/%s not found (404); dropping launch task\n",
				task.JobID, task.JobName, task.RepoOwner, task.RepoName)
			return true, nil
		}
		return false, fmt.Errorf("failed to fetch status for job %d (%s/%s): %w", task.JobID, task.RepoOwner, task.RepoName, err)
	}
	if isJobCancelledWithoutRunner(job) {
		log.Printf("Job %d (%q) completed with conclusion %q and no runner assigned; dropping launch task\n",
			task.JobID, task.JobName, job.GetConclusion())
		return true, nil
	}
	return false, nil
}
