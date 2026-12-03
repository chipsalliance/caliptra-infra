// Licensed under the Apache-2.0 license

package runner

import (
	"context"
	_ "embed"
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"os"
	"sort"
	"strconv"
	"time"

	compute "cloud.google.com/go/compute/apiv1"
	"cloud.google.com/go/compute/apiv1/computepb"
	"github.com/GoogleCloudPlatform/functions-framework-go/functions"
	"github.com/google/go-github/v53/github"
	"google.golang.org/protobuf/proto"
)

// Flow:
//
// * GitHub sends job-queued webhook to runner-launch
// * runner-launch validates the webhook and enqueues a Cloud Task
// * Cloud Tasks invokes runner-launch-worker (with retries on stockout/quota/transient errors)
// * runner-launch-worker asks GitHub for a just-in-time runner:
//   https://docs.github.com/en/rest/actions/self-hosted-runners?apiVersion=2022-11-28#create-configuration-for-a-just-in-time-runner-for-an-organization
// * runner-launch-worker creates and starts the GCE VM

var gcpZone = envVar("GCP_ZONE")
var gcpProject = envVar("GCP_PROJECT")
var githubOrg = envVar("GITHUB_ORG")

const imageBuilderInstanceName = "github-runner-image-builder"

func envVar(name string) string {
	val, found := os.LookupEnv(name)
	if !found || val == "" {
		panic(fmt.Sprintf("Environment variable %v not found", name))
	}
	return val
}

func init() {
	functions.HTTP("RunnerCleanup", handleCleanup)
	functions.HTTP("RunnerLaunch", handleLaunch)
	functions.HTTP("RunnerLaunchWorker", handleLaunchWorker)
	functions.HTTP("RunnerBuildImage", handleBuildImage)
}

func readAppId() (int64, error) {
	env, found := os.LookupEnv("GITHUB_APP_ID")
	if !found {
		return 0, fmt.Errorf("environment variable GITHUB_APP_ID not set")
	}
	return strconv.ParseInt(env, 10, 64)
}
func handleCleanup(w http.ResponseWriter, r *http.Request) {
	ctx := context.Background()
	err := Cleanup(ctx)
	if err != nil {
		log.Printf("Cleanup error: %v\n", err)
		http.Error(w, "", http.StatusInternalServerError)
	}
}

func handleLaunch(w http.ResponseWriter, r *http.Request) {
	if r.Method != "POST" {
		http.Error(w, "Must be POST", http.StatusBadRequest)
		return
	}
	secretToken, err := os.ReadFile("/etc/secrets/caliptra-gce-ci-github-webhook-secret-txt/latest")
	if err != nil {
		log.Printf("Error reading webhook secret: %v\n", err)
		http.Error(w, "", http.StatusInternalServerError)
		return
	}
	payload, err := github.ValidatePayload(r, secretToken)
	if err != nil {
		log.Printf("Error validating payload: %v\n", err)
		http.Error(w, "", http.StatusInternalServerError)
		return
	}
	log.Println(string(payload))
	event, err := github.ParseWebHook(github.WebHookType(r), payload)
	if err != nil {
		log.Printf("Error parsing webhook: %v\n", err)
		http.Error(w, "", http.StatusInternalServerError)
		return
	}
	log.Printf("%+v\n", event)
	ctx := r.Context()
	switch event := event.(type) {
	case *github.WorkflowJobEvent:
		job := event.GetWorkflowJob()
		if event.GetAction() == "queued" {
			labels := job.Labels
			log.Printf("Received 'queued' event for Job ID: %v, Name: %q, Labels: %v\n", job.GetID(), job.GetName(), labels)
			_, err := MachineInfoFromLabels(labels)
			if err != nil {
				log.Printf("Job %v (%q) doesn't have a label we care about: %v\n", job.GetID(), job.GetName(), err)
				return
			}
			installation := event.GetInstallation()
			repo := event.GetRepo()
			task := LaunchTask{
				JobID:          job.GetID(),
				JobName:        job.GetName(),
				RepoOwner:      repo.GetOwner().GetLogin(),
				RepoName:       repo.GetName(),
				InstallationID: installation.GetID(),
				Labels:         labels,
			}
			log.Printf("Enqueueing runner launch for job %v (%q), installation: %v\n", task.JobID, task.JobName, task.InstallationID)
			if err := EnqueueLaunchTask(ctx, task); err != nil {
				log.Printf("Error enqueueing runner launch for job %v: %v\n", task.JobID, err)
				http.Error(w, "", http.StatusInternalServerError)
				return
			}
			log.Printf("Successfully enqueued runner launch for job %v\n", task.JobID)
		} else {
			log.Printf("Ignoring event action %q for Job ID: %v\n", event.GetAction(), job.GetID())
		}
	default:
		log.Printf("Received unhandled event type: %T\n", event)
	}
}

type launchWorkerDeps struct {
	checkCancelled func(ctx context.Context, task LaunchTask) (bool, error)
	launch         func(ctx context.Context, task LaunchTask) error
}

func handleLaunchWorker(w http.ResponseWriter, r *http.Request) {
	var client *github.Client
	getClient := func(installationID int64) (*github.Client, error) {
		if client != nil {
			return client, nil
		}
		appID, err := readAppId()
		if err != nil {
			return nil, fmt.Errorf("error reading app id: %w", err)
		}
		client, err = GithubClient(appID, installationID)
		if err != nil {
			return nil, fmt.Errorf("error creating GitHub client: %w", err)
		}
		return client, nil
	}

	serveLaunchWorker(w, r, launchWorkerDeps{
		checkCancelled: func(ctx context.Context, task LaunchTask) (bool, error) {
			c, err := getClient(task.InstallationID)
			if err != nil {
				return false, err
			}
			return shouldDropCancelledJob(ctx, c, task)
		},
		launch: func(ctx context.Context, task LaunchTask) error {
			c, err := getClient(task.InstallationID)
			if err != nil {
				return err
			}
			return Launch(ctx, c, task.Labels)
		},
	})
}

func isRetryAttempt(retryCount string) bool {
	return retryCount != "" && retryCount != "0"
}

func serveLaunchWorker(w http.ResponseWriter, r *http.Request, deps launchWorkerDeps) {
	if r.Method != "POST" {
		http.Error(w, "Must be POST", http.StatusBadRequest)
		return
	}

	retryCount := r.Header.Get("X-CloudTasks-TaskRetryCount")
	var task LaunchTask
	if err := json.NewDecoder(r.Body).Decode(&task); err != nil {
		// Return 200 so Cloud Tasks does not retry permanently malformed payloads.
		log.Printf("Dropping malformed launch task (retry=%q): %v\n", retryCount, err)
		w.WriteHeader(http.StatusOK)
		return
	}
	if len(task.Labels) == 0 || task.InstallationID == 0 {
		log.Printf("Dropping incomplete launch task for job %v (retry=%q): missing labels or installation_id\n", task.JobID, retryCount)
		w.WriteHeader(http.StatusOK)
		return
	}
	if _, err := MachineInfoFromLabels(task.Labels); err != nil {
		log.Printf("Dropping launch task for job %v (%q, retry=%q): invalid labels %v: %v\n", task.JobID, task.JobName, retryCount, task.Labels, err)
		w.WriteHeader(http.StatusOK)
		return
	}

	ctx := r.Context()
	log.Printf("Processing launch task for job %v (%q), labels: %v, retry: %q\n", task.JobID, task.JobName, task.Labels, retryCount)

	// Only check job status on retries. Immediately after the webhook fires,
	// GitHub's REST API can briefly return 404 due to eventual consistency,
	// which would otherwise drop a live job on its first attempt.
	if isRetryAttempt(retryCount) {
		dropped, err := deps.checkCancelled(ctx, task)
		if err != nil {
			log.Printf("Error checking status for job %v (retry=%q): %v\n", task.JobID, retryCount, err)
			http.Error(w, "", http.StatusInternalServerError)
			return
		}
		if dropped {
			w.WriteHeader(http.StatusOK)
			return
		}
	}

	if err := deps.launch(ctx, task); err != nil {
		log.Printf("Error launching runner for job %v (retry=%q): %v\n", task.JobID, retryCount, err)
		http.Error(w, "", http.StatusInternalServerError)
		return
	}
	log.Printf("Successfully launched runner for job %v (retry=%q)\n", task.JobID, retryCount)
	w.WriteHeader(http.StatusOK)
}
func handleBuildImage(w http.ResponseWriter, r *http.Request) {
	ctx := context.Background()
	err := BuildImage(ctx)
	if err != nil {
		log.Printf("Error: %v\n", err)
		http.Error(w, "", http.StatusInternalServerError)
	}
}

func singleDisk(image string, size int64, zone string) []*computepb.AttachedDisk {
	return []*computepb.AttachedDisk{
		{
			InitializeParams: &computepb.AttachedDiskInitializeParams{
				DiskSizeGb:  proto.Int64(size),
				SourceImage: proto.String(image),
				DiskType: proto.String(
					fmt.Sprintf("https://www.googleapis.com/compute/v1/projects/%v/zones/%v/diskTypes/pd-ssd", gcpProject, zone)),
			},
			AutoDelete: proto.Bool(true),
			Boot:       proto.Bool(true),
			Type:       proto.String(computepb.AttachedDisk_PERSISTENT.String()),
		},
	}
}

func metadata(kv map[string]string) *computepb.Metadata {
	result := computepb.Metadata{}
	keys := []string{}
	for k := range kv {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		result.Items = append(result.Items, &computepb.Items{
			Key:   proto.String(k),
			Value: proto.String(kv[k]),
		})
	}
	return &result
}

func cleanupFailedInstance(ctx context.Context, instances *compute.InstancesClient, zone string, name string) {
	deleteCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 30*time.Second)
	defer cancel()
	instanceDelete(deleteCtx, instances, zone, name)
}

func createInstanceAndStart(ctx context.Context, instances *compute.InstancesClient, req *computepb.InsertInstanceRequest) error {
	name := req.GetInstanceResource().GetName()
	zone := req.Zone
	log.Printf("Creating VM instance %v in zone %v\n", name, zone)
	op, err := instances.Insert(ctx, req)
	if err != nil {
		log.Printf("Failed to insert VM instance %v in zone %v: %v\n", name, zone, err)
		return err
	}
	err = op.Wait(ctx)
	if err != nil {
		log.Printf("Error waiting for VM instance %v insertion in zone %v: %v\n", name, zone, err)
		if ctx.Err() != nil {
			// Insert was accepted before the request context timed out or was
			// cancelled; best-effort delete so a stray VM does not idle for 61h.
			cleanupFailedInstance(ctx, instances, zone, name)
		}
		return err
	}
	log.Printf("Starting VM instance %v in zone %v\n", name, zone)
	op, err = instances.Start(ctx, &computepb.StartInstanceRequest{
		Project:  req.Project,
		Zone:     zone,
		Instance: name,
	})
	if err != nil {
		log.Printf("Failed to start VM instance %v in zone %v: %v\n", name, zone, err)
		cleanupFailedInstance(ctx, instances, zone, name)
		return err
	}
	err = op.Wait(ctx)
	if err != nil {
		log.Printf("Error waiting for VM instance %v to start in zone %v: %v\n", name, zone, err)
		cleanupFailedInstance(ctx, instances, zone, name)
		return err
	}
	log.Printf("VM instance %v is running in zone %v\n", name, zone)
	return nil
}

func instanceDelete(ctx context.Context, instances *compute.InstancesClient, zone string, name string) error {
	log.Printf("Deleting VM %v in zone %v\n", name, zone)
	op, err := instances.Delete(ctx, &computepb.DeleteInstanceRequest{
		Project:  gcpProject,
		Zone:     zone,
		Instance: name,
	})
	if err != nil {
		log.Printf("Unable to delete %v VM in zone %v: %v\n", name, zone, err)
		return err
	}
	err = op.Wait(ctx)
	if err != nil {
		log.Printf("Unable to delete %v VM in zone %v: %v\n", name, zone, err)
		return err
	}
	return nil
}

func instanceState(ctx context.Context, instances *compute.InstancesClient, name string) (*computepb.Instance, error) {
	result, err := instances.Get(ctx, &computepb.GetInstanceRequest{
		Project:  gcpProject,
		Zone:     gcpZone,
		Instance: name,
	})
	if err != nil {
		return nil, err
	}
	return result, nil
}

func findItem(items []*computepb.GuestAttributesEntry, name string) string {
	for _, item := range items {
		if item.GetKey() == name {
			return item.GetValue()
		}
	}
	return ""
}

type serialCollector struct {
	next int64
}

func (s *serialCollector) printLatest(ctx context.Context, instances *compute.InstancesClient) {
	r, err := instances.GetSerialPortOutput(ctx, &computepb.GetSerialPortOutputInstanceRequest{
		Project:  gcpProject,
		Zone:     gcpZone,
		Instance: imageBuilderInstanceName,
		Port:     proto.Int32(1),
		Start:    proto.Int64(s.next),
	})
	if err != nil {
		return
	}
	fmt.Print(r.GetContents())
	s.next = r.GetNext()
}

func defaultNetworks() []*computepb.NetworkInterface {
	return []*computepb.NetworkInterface{
		{
			Name: proto.String("global/networks/default"),
			AccessConfigs: []*computepb.AccessConfig{
				{
					Type: proto.String("ONE_TO_ONE_NAT"),
					Name: proto.String("The Internet"),
				},
			},
		},
	}
}
