// Licensed under the Apache-2.0 license

package runner

import (
	"context"
	"crypto/rand"
	_ "embed"
	"encoding/hex"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"strings"
	"time"

	compute "cloud.google.com/go/compute/apiv1"
	"cloud.google.com/go/compute/apiv1/computepb"
	"github.com/google/go-github/v53/github"
	"google.golang.org/protobuf/proto"

	ghinstallation "github.com/bradleyfalzon/ghinstallation/v2"
)

//go:embed scripts/launch_runner.sh
var launchStartupScript string

func randId() string {
	result := make([]byte, 16)
	_, err := rand.Read(result)
	if err != nil {
		panic(err)
	}
	return hex.EncodeToString(result)
}

func GithubClient(appID int64, installationID int64) (*github.Client, error) {
	transport, err := ghinstallation.NewKeyFromFile(http.DefaultTransport, appID, installationID, "/etc/secrets/caliptra-gce-ci-github-private-key-pem/latest")
	if err != nil {
		return nil, err
	}
	return github.NewClient(&http.Client{Transport: transport}), nil
}

type RunnerInfo struct {
	ID        int64
	Name      string
	JitConfig string
}

type MachineConfig struct {
	MachineTypeLabel string
}

func GitHubRegisterRunner(ctx context.Context, client *github.Client, labels []string, name string) (RunnerInfo, error) {
	if name == "" {
		name = fmt.Sprintf("gce-github-runner-%v", randId())
	}
	log.Printf("Registering JIT runner with name %q and labels %v\n", name, labels)
	// go-github v53's JITRunnerConfig only exposes EncodedJITConfig and omits
	// runner.id, so decode the response directly so failed launches can
	// deregister the unused runner.
	req, err := client.NewRequest(
		http.MethodPost,
		fmt.Sprintf("orgs/%v/actions/runners/generate-jitconfig", githubOrg),
		&github.GenerateJITConfigRequest{
			Name:          name,
			RunnerGroupID: 1,
			Labels:        labels,
		},
	)
	if err != nil {
		return RunnerInfo{}, fmt.Errorf("failed to build JIT config request: %w", err)
	}
	var out struct {
		Runner struct {
			ID int64 `json:"id"`
		} `json:"runner"`
		EncodedJITConfig string `json:"encoded_jit_config"`
	}
	response, err := client.Do(ctx, req, &out)
	if err != nil {
		if response != nil {
			log.Printf("Github API error response: %+v\n", response.Body)
		}
		return RunnerInfo{}, fmt.Errorf("failed to generate JIT config: %w", err)
	}
	log.Printf("Successfully generated JIT config for runner %q (ID %d)\n", name, out.Runner.ID)
	return RunnerInfo{
		ID:        out.Runner.ID,
		Name:      name,
		JitConfig: out.EncodedJITConfig,
	}, nil
}

func deregisterRunner(ctx context.Context, client *github.Client, runner RunnerInfo) {
	if runner.ID == 0 {
		log.Printf("Skipping deregistration for runner %q: missing runner ID\n", runner.Name)
		return
	}
	cctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 30*time.Second)
	defer cancel()
	if _, err := client.Actions.RemoveOrganizationRunner(cctx, githubOrg, runner.ID); err != nil {
		log.Printf("Failed to deregister runner %q (ID %d): %v\n", runner.Name, runner.ID, err)
		return
	}
	log.Printf("Deregistered unused runner %q (ID %d)\n", runner.Name, runner.ID)
}

func getMachineType(label string) string {
	baseMachineTypes := []string{
		"e2-standard-2", "e2-standard-4", "e2-standard-8", "e2-standard-16", "e2-standard-32",
		"e2-highcpu-2", "e2-highcpu-4", "e2-highcpu-8", "e2-highcpu-16", "e2-highcpu-32",
		"n2d-highcpu-64", "n2d-highcpu-80", "n2d-highcpu-96",
	}
	for _, bt := range baseMachineTypes {
		if label == bt || strings.HasPrefix(label, bt+"-") {
			return bt
		}
	}
	return ""
}

type MachineInfo struct {
	machineType    string
	hasFpgaTools   bool
	hasVck190Tools bool
	hasBigDisk     bool
	isAI           bool
	isReporter     bool
}

func MachineInfoFromLabels(labels []string) (MachineInfo, error) {
	result := MachineInfo{}

	for _, item := range labels {
		label := item
		isAI := false
		if strings.HasSuffix(label, "-AI") {
			label = strings.TrimSuffix(label, "-AI")
			isAI = true
		}
		isReporter := false
		if strings.HasSuffix(label, "-reporter") {
			label = strings.TrimSuffix(label, "-reporter")
			isReporter = true
		}
		mt := getMachineType(label)
		if mt != "" {
			if result.machineType != "" && result.machineType != mt {
				return result, fmt.Errorf("multiple machine type labels: %v, %v", result.machineType, mt)
			}
			result.machineType = mt
			if isAI {
				result.isAI = true
			}
			if isReporter {
				result.isReporter = true
			}
			if strings.Contains(label, "-fpga-tools") {
				result.hasFpgaTools = true
			}
			if strings.Contains(label, "-vck190-tools") {
				result.hasVck190Tools = true
			}
			if strings.Contains(label, "-big-disk") {
				result.hasBigDisk = true
			}
			if strings.Contains(label, "-reporter") {
				result.isReporter = true
			}
		}
		if item == "fpga-tools" {
			result.hasFpgaTools = true
		}
		if item == "vck190-tools" {
			result.hasVck190Tools = true
		}
		if item == "big-disk" {
			result.hasBigDisk = true
		}
		if item == "reporter" {
			result.isReporter = true
		}
	}
	if result.machineType == "" {
		return result, errors.New("missing machine type label")
	}

	return result, nil
}

// parseCandidateZones returns the ordered list of zones to try when launching
// a runner. Jobs that attach zonal read-only disks (fpga-tools or vck190-tools)
// are pinned to primaryZone, where those disks live. All other jobs try
// primaryZone first and fall back to any additional zones listed in zonesEnv.
func parseCandidateZones(primaryZone string, zonesEnv string, machineInfo MachineInfo) []string {
	if machineInfo.hasFpgaTools || machineInfo.hasVck190Tools {
		return []string{primaryZone}
	}
	seen := map[string]bool{primaryZone: true}
	zones := []string{primaryZone}
	for _, z := range strings.Split(zonesEnv, ",") {
		z = strings.TrimSpace(z)
		if z == "" || seen[z] {
			continue
		}
		seen[z] = true
		zones = append(zones, z)
	}
	return zones
}

// isZoneCapacityError reports whether err is a GCE zonal stockout error that
// can be resolved by retrying in another zone within the same region.
// Regional errors like QUOTA_EXCEEDED return false so we don't pointlessly try
// every zone in the region before letting Cloud Tasks back off.
func isZoneCapacityError(err error) bool {
	if err == nil {
		return false
	}
	msg := err.Error()
	return strings.Contains(msg, "ZONE_RESOURCE_POOL_EXHAUSTED") ||
		strings.Contains(msg, "RESOURCE_POOL_EXHAUSTED")
}

func launchAcrossZones(zones []string, tryZone func(zone string) error) error {
	var lastErr error
	for i, zone := range zones {
		err := tryZone(zone)
		if err == nil {
			return nil
		}
		lastErr = err
		if i < len(zones)-1 && isZoneCapacityError(err) {
			log.Printf("Zone %q exhausted capacity; falling back to next zone (%v)\n", zone, err)
			continue
		}
		return err
	}
	return lastErr
}

func buildRunnerInstance(runner RunnerInfo, machineInfo MachineInfo, zone string) *computepb.Instance {
	bootDiskSize := int64(32)
	if machineInfo.hasVck190Tools {
		bootDiskSize = 128
	} else if machineInfo.hasBigDisk {
		bootDiskSize = 128
	}

	disks := singleDisk("global/images/family/github-runner", bootDiskSize, zone)

	if machineInfo.hasFpgaTools {
		disks = append(disks, &computepb.AttachedDisk{
			Source: proto.String(fmt.Sprintf("zones/%s/disks/fpga-tools", zone)),
			Mode:   proto.String("READ_ONLY"),
		})
	}
	if machineInfo.hasVck190Tools {
		disks = append(disks, &computepb.AttachedDisk{
			Source: proto.String(fmt.Sprintf("zones/%s/disks/vck190-tools", zone)),
			Mode:   proto.String("READ_ONLY"),
		})
	}

	script := strings.ReplaceAll(launchStartupScript, "${JITCONFIG}", runner.JitConfig)

	instance := &computepb.Instance{
		Name:        proto.String(runner.Name),
		Disks:       disks,
		MachineType: proto.String(fmt.Sprintf("zones/%v/machineTypes/%v", zone, machineInfo.machineType)),
		Metadata: metadata(map[string]string{
			"enable-guest-attributes": "TRUE",
			"serial-port-enable":      "TRUE",
			"startup-script":          script,
		}),
		Labels: map[string]string{
			"gce-github-runner": "",
		},
		NetworkInterfaces: defaultNetworks(),
	}

	if machineInfo.isReporter {
		instance.ServiceAccounts = []*computepb.ServiceAccount{
			{
				Email: proto.String(fmt.Sprintf("reporter@%v.iam.gserviceaccount.com", gcpProject)),
				Scopes: []string{
					"https://www.googleapis.com/auth/cloud-platform",
				},
			},
		}
	} else if machineInfo.isAI {
		instance.ServiceAccounts = []*computepb.ServiceAccount{
			{
				Email: proto.String(fmt.Sprintf("ai-runner@%v.iam.gserviceaccount.com", gcpProject)),
				Scopes: []string{
					"https://www.googleapis.com/auth/cloud-platform",
				},
			},
		}
	}

	return instance
}

// Launch registers an ephemeral JIT runner and starts a GCE VM for it, falling
// back across candidate zones on zonal capacity stockouts.
func Launch(ctx context.Context, client *github.Client, labels []string) error {
	machineInfo, err := MachineInfoFromLabels(labels)
	if err != nil {
		return err
	}
	zones := parseCandidateZones(gcpZone, os.Getenv("GCP_ZONES"), machineInfo)
	log.Printf("Launching runner with machine type %q (FPGA: %v, VCK190: %v, BigDisk: %v, AI: %v, Reporter: %v, Zones: %v)\n",
		machineInfo.machineType, machineInfo.hasFpgaTools, machineInfo.hasVck190Tools, machineInfo.hasBigDisk, machineInfo.isAI, machineInfo.isReporter, zones)

	instances, err := compute.NewInstancesRESTClient(ctx)
	if err != nil {
		return err
	}
	defer instances.Close()

	runner, err := GitHubRegisterRunner(ctx, client, labels, "")
	if err != nil {
		return err
	}

	err = launchAcrossZones(zones, func(zone string) error {
		return createInstanceAndStart(ctx, instances, &computepb.InsertInstanceRequest{
			Project:          gcpProject,
			Zone:             zone,
			InstanceResource: buildRunnerInstance(runner, machineInfo, zone),
		})
	})
	if err != nil {
		deregisterRunner(ctx, client, runner)
		return err
	}
	return nil
}
