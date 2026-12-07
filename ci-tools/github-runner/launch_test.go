// Licensed under the Apache-2.0 license

package runner

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/url"
	"reflect"
	"testing"

	"github.com/google/go-github/v53/github"
)

func TestMachineInfoFromLabels(t *testing.T) {
	tests := []struct {
		name        string
		labels      []string
		expected    MachineInfo
		expectError bool
	}{
		{
			name:   "basic machine type",
			labels: []string{"self-hosted", "e2-standard-4"},
			expected: MachineInfo{
				machineType: "e2-standard-4",
			},
		},
		{
			name:   "machine with reporter suffix",
			labels: []string{"self-hosted", "e2-standard-4-reporter"},
			expected: MachineInfo{
				machineType: "e2-standard-4",
				isReporter:  true,
			},
		},
		{
			name:   "machine with reporter and big-disk",
			labels: []string{"self-hosted", "e2-standard-8-reporter-big-disk"},
			expected: MachineInfo{
				machineType: "e2-standard-8",
				hasBigDisk:  true,
				isReporter:  true,
			},
		},
		{
			name:   "machine with big-disk and reporter suffix",
			labels: []string{"self-hosted", "e2-standard-8-big-disk-reporter"},
			expected: MachineInfo{
				machineType: "e2-standard-8",
				hasBigDisk:  true,
				isReporter:  true,
			},
		},
		{
			name:   "machine with separate reporter label",
			labels: []string{"self-hosted", "e2-standard-4", "reporter"},
			expected: MachineInfo{
				machineType: "e2-standard-4",
				isReporter:  true,
			},
		},
		{
			name:   "machine with AI suffix",
			labels: []string{"self-hosted", "e2-standard-8-AI"},
			expected: MachineInfo{
				machineType: "e2-standard-8",
				isAI:        true,
			},
		},
		{
			name:   "machine with fpga-tools",
			labels: []string{"self-hosted", "e2-standard-16-fpga-tools"},
			expected: MachineInfo{
				machineType:  "e2-standard-16",
				hasFpgaTools: true,
			},
		},
		{
			name:   "machine with vck190-tools",
			labels: []string{"self-hosted", "e2-standard-32-vck190-tools"},
			expected: MachineInfo{
				machineType:    "e2-standard-32",
				hasVck190Tools: true,
			},
		},
		{
			name:        "missing machine type",
			labels:      []string{"self-hosted", "reporter"},
			expectError: true,
		},
		{
			name:        "multiple machine types",
			labels:      []string{"e2-standard-4", "e2-standard-8"},
			expectError: true,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			actual, err := MachineInfoFromLabels(tc.labels)
			if tc.expectError {
				if err == nil {
					t.Fatalf("expected error, got nil")
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if !reflect.DeepEqual(actual, tc.expected) {
				t.Fatalf("mismatch: got %+v, want %+v", actual, tc.expected)
			}
		})
	}
}

func TestGitHubRegisterAndDeregisterRunner(t *testing.T) {
	var gotRegisterReq github.GenerateJITConfigRequest
	var deletedPath string

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/orgs/"+githubOrg+"/actions/runners/generate-jitconfig":
			if err := json.NewDecoder(r.Body).Decode(&gotRegisterReq); err != nil {
				t.Errorf("failed to decode register request: %v", err)
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"runner":{"id":987654,"name":"test-runner"},"encoded_jit_config":"encoded-secret"}`))
		case r.Method == http.MethodDelete:
			deletedPath = r.URL.Path
			w.WriteHeader(http.StatusNoContent)
		default:
			t.Errorf("unexpected request: %s %s", r.Method, r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	client := github.NewClient(srv.Client())
	baseURL, err := url.Parse(srv.URL + "/")
	if err != nil {
		t.Fatalf("parse server url: %v", err)
	}
	client.BaseURL = baseURL

	info, err := GitHubRegisterRunner(context.Background(), client, []string{"e2-standard-8-big-disk"}, "test-runner")
	if err != nil {
		t.Fatalf("GitHubRegisterRunner returned error: %v", err)
	}
	if info.ID != 987654 {
		t.Fatalf("RunnerInfo.ID = %d, want 987654", info.ID)
	}
	if info.Name != "test-runner" {
		t.Fatalf("RunnerInfo.Name = %q, want %q", info.Name, "test-runner")
	}
	if info.JitConfig != "encoded-secret" {
		t.Fatalf("RunnerInfo.JitConfig = %q, want %q", info.JitConfig, "encoded-secret")
	}
	if !reflect.DeepEqual(gotRegisterReq.Labels, []string{"e2-standard-8-big-disk"}) {
		t.Fatalf("registered labels = %v, want [e2-standard-8-big-disk]", gotRegisterReq.Labels)
	}
	if gotRegisterReq.RunnerGroupID != 1 {
		t.Fatalf("RunnerGroupID = %d, want 1", gotRegisterReq.RunnerGroupID)
	}

	// Deregistration must still succeed even when the caller's context is already cancelled.
	cancelledCtx, cancel := context.WithCancel(context.Background())
	cancel()
	deregisterRunner(cancelledCtx, client, info)

	wantDeletePath := "/orgs/" + githubOrg + "/actions/runners/987654"
	if deletedPath != wantDeletePath {
		t.Fatalf("DELETE path = %q, want %q", deletedPath, wantDeletePath)
	}
}

func TestParseCandidateZones(t *testing.T) {
	tests := []struct {
		name        string
		primaryZone string
		zonesEnv    string
		machineInfo MachineInfo
		want        []string
	}{
		{
			name:        "unset GCP_ZONES falls back to primary zone",
			primaryZone: "us-central1-a",
			zonesEnv:    "",
			machineInfo: MachineInfo{machineType: "e2-standard-8", hasBigDisk: true},
			want:        []string{"us-central1-a"},
		},
		{
			name:        "big-disk uses all zones with primary first and deduplicated",
			primaryZone: "us-central1-a",
			zonesEnv:    "us-central1-b, us-central1-a, us-central1-c, , us-central1-f, us-central1-b",
			machineInfo: MachineInfo{machineType: "e2-standard-8", hasBigDisk: true},
			want:        []string{"us-central1-a", "us-central1-b", "us-central1-c", "us-central1-f"},
		},
		{
			name:        "fpga-tools pinned to primary zone",
			primaryZone: "us-central1-a",
			zonesEnv:    "us-central1-a,us-central1-b,us-central1-c,us-central1-f",
			machineInfo: MachineInfo{machineType: "e2-standard-16", hasFpgaTools: true},
			want:        []string{"us-central1-a"},
		},
		{
			name:        "vck190-tools pinned to primary zone",
			primaryZone: "us-central1-a",
			zonesEnv:    "us-central1-a,us-central1-b,us-central1-c,us-central1-f",
			machineInfo: MachineInfo{machineType: "e2-standard-32", hasVck190Tools: true},
			want:        []string{"us-central1-a"},
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got := parseCandidateZones(tc.primaryZone, tc.zonesEnv, tc.machineInfo)
			if !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("parseCandidateZones = %v, want %v", got, tc.want)
			}
		})
	}
}

func TestIsZoneCapacityError(t *testing.T) {
	tests := []struct {
		name string
		err  error
		want bool
	}{
		{name: "nil", err: nil, want: false},
		{
			name: "ZONE_RESOURCE_POOL_EXHAUSTED_WITH_DETAILS",
			err:  errors.New(`googleapi: Error 503: SERVICE UNAVAILABLE: errors:{code:"ZONE_RESOURCE_POOL_EXHAUSTED_WITH_DETAILS"}`),
			want: true,
		},
		{
			name: "ZONE_RESOURCE_POOL_EXHAUSTED",
			err:  errors.New("ZONE_RESOURCE_POOL_EXHAUSTED"),
			want: true,
		},
		{
			name: "regional QUOTA_EXCEEDED does not trigger zone fallback",
			err:  errors.New(`googleapi: Error 403: FORBIDDEN: errors:{code:"QUOTA_EXCEEDED"}`),
			want: false,
		},
		{
			name: "generic error",
			err:  errors.New("permission denied"),
			want: false,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			if got := isZoneCapacityError(tc.err); got != tc.want {
				t.Fatalf("isZoneCapacityError(%v) = %v, want %v", tc.err, got, tc.want)
			}
		})
	}
}

func TestLaunchAcrossZones(t *testing.T) {
	zones := []string{"us-central1-a", "us-central1-b", "us-central1-c"}
	stockoutErr := errors.New(`googleapi: Error 503: errors:{code:"ZONE_RESOURCE_POOL_EXHAUSTED_WITH_DETAILS"}`)
	quotaErr := errors.New(`googleapi: Error 403: errors:{code:"QUOTA_EXCEEDED"}`)

	t.Run("falls back to later zone on stockout", func(t *testing.T) {
		var tried []string
		err := launchAcrossZones(zones, func(zone string) error {
			tried = append(tried, zone)
			if zone != "us-central1-c" {
				return stockoutErr
			}
			return nil
		})
		if err != nil {
			t.Fatalf("expected success on fallback zone, got: %v", err)
		}
		if !reflect.DeepEqual(tried, zones) {
			t.Fatalf("tried zones = %v, want %v", tried, zones)
		}
	})

	t.Run("stops immediately on regional quota error", func(t *testing.T) {
		var tried []string
		err := launchAcrossZones(zones, func(zone string) error {
			tried = append(tried, zone)
			return quotaErr
		})
		if !errors.Is(err, quotaErr) {
			t.Fatalf("err = %v, want %v", err, quotaErr)
		}
		if !reflect.DeepEqual(tried, []string{"us-central1-a"}) {
			t.Fatalf("tried zones = %v, want only [us-central1-a]", tried)
		}
	})

	t.Run("returns error when all zones stocked out", func(t *testing.T) {
		var tried []string
		err := launchAcrossZones(zones, func(zone string) error {
			tried = append(tried, zone)
			return stockoutErr
		})
		if !errors.Is(err, stockoutErr) {
			t.Fatalf("err = %v, want %v", err, stockoutErr)
		}
		if !reflect.DeepEqual(tried, zones) {
			t.Fatalf("tried zones = %v, want %v", tried, zones)
		}
	})
}

func TestZoneNameFromScope(t *testing.T) {
	if got := zoneNameFromScope("zones/us-central1-b", "https://www.googleapis.com/compute/v1/projects/caliptra-github-ci/zones/us-central1-b"); got != "us-central1-b" {
		t.Fatalf("got %q, want us-central1-b", got)
	}
	if got := zoneNameFromScope("zones/us-central1-f", ""); got != "us-central1-f" {
		t.Fatalf("got %q, want us-central1-f", got)
	}
}
