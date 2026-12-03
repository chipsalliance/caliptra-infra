# Licensed under the Apache-2.0 license

{
  pkgs,
  rtool,
  fpga-boss,
  user,
  ...
}:
rec {
  download-image = pkgs.writeShellScriptBin "download-image" ''
    set -euo pipefail
    if [ $# -lt 1 ]; then
      echo "Usage: download-image <artifact_name> [branch=main] [repo=caliptra-infra]" >&2
      exit 1
    fi
    export GCP_ZONE="us-central1"
    export GITHUB_ORG="chipsalliance"
    export GCP_PROJECT="caliptra-github-ci"
    ARTIFACT="$1"
    BRANCH="''${2:-main}"
    REPO="''${3:-caliptra-infra}"
    ${rtool}/bin/rtool download_artifact 379559 40993215 fpga-image.yml "$ARTIFACT" "$BRANCH" "$REPO"
  '';
  sync-images = pkgs.writeShellScriptBin "sync-images" ''
    export GCP_ZONE="us-central1"
    export GITHUB_ORG="chipsalliance"
    export GCP_PROJECT="caliptra-github-ci"

    cd /home/${user}
    set -eux
    DATE_SUFFIX=$(date +%Y%m%d)

    mkdir -p ci-images
    pushd ci-images

    for VARIANT in "caliptra-fpga-image-core" "caliptra-fpga-image-subsystem" "caliptra-fpga-image-zcu104"; do
        ${rtool}/bin/rtool download_artifact 379559 40993215 fpga-image.yml "$VARIANT" main caliptra-infra > "$VARIANT.zip"
        ${pkgs.unzip}/bin/unzip -o "$VARIANT.zip"
        (mv "$VARIANT.img" "$VARIANT.img.old.$DATE_SUFFIX" || true)
        mv image.img "$VARIANT.img"
        rm "$VARIANT.zip"
    done

    if [ -f zcu104.img ] && [ ! -L zcu104.img ]; then
        mv zcu104.img "zcu104.img.old.$DATE_SUFFIX"
    fi
    ln -sfn caliptra-fpga-image-zcu104.img zcu104.img

    popd

    mkdir -p dev-images
    pushd dev-images

    for VARIANT in "caliptra-fpga-image-core-dev" "caliptra-fpga-image-subsystem-dev" "caliptra-fpga-image-zcu104-dev"; do
        ${rtool}/bin/rtool download_artifact 379559 40993215 fpga-image.yml "$VARIANT" main caliptra-infra > "$VARIANT.zip"
        ${pkgs.unzip}/bin/unzip -o "$VARIANT.zip"
        (mv "$VARIANT.img" "$VARIANT.img.old.$DATE_SUFFIX" || true)
        mv dev-image.img "$VARIANT.img"
        rm "$VARIANT.zip"
    done

    popd
  '';
  image-cleanup = pkgs.writeShellScriptBin "image-cleanup" ''
    set -eux
    for dir in "/home/${user}/ci-images" "/home/${user}/dev-images"; do
        cd $dir
        ${pkgs.fd}/bin/fd --glob "*.img*.old*" --change-older-than "4 weeks" -X rm
    done
  '';
  fpga-boss-script = pkgs.writeShellScriptBin "fpga.sh" ''
    #!${pkgs.bash}/bin/bash
    export GCP_ZONE="us-central1"
    export GITHUB_ORG="chipsalliance"
    export GCP_PROJECT="caliptra-github-ci"

    RAND_POSTFIX=$(${pkgs.python3}/bin/python3 -c 'import random; print("".join(random.choice("0123456789ABCDEF") for i in range(16)))')

    # check if we operate on ZCU_SDWIRE or USBSDMUX
    if [[ -z $USB_SDMUX ]] && [[ -n $ZCU_SDWIRE ]]; then
      SD_MUX="--sdwire $ZCU_SDWIRE"
    elif [[ -n $USB_SDMUX ]] && [[ -z $ZCU_SDWIRE ]]; then
      SD_MUX="--usbsdmux $USB_SDMUX"
    else
      echo "Invalid combination of ZCU_SDWIRE and USB_SDMUX"
      exit 1
    fi

    ${fpga-boss}/bin/caliptra-fpga-boss --zcu104 $ZCU_FTDI $SD_MUX serve $IMAGE -- ${rtool}/bin/rtool jitconfig "$FPGA_TARGET" 379559 40993215 "$IDENTIFIER-$RAND_POSTFIX"
  '';
  usb-setup = pkgs.writeShellScriptBin "usb-setup.sh" ''
    #!${pkgs.bash}/bin/bash
    ZCU_ID="0403:6011"
    SDWIRE_ID="04e8:6001"

    echo "Listening for ZCU104 and SDWire connections..."
    echo "------------------------------------------------"

    # Monitor dmesg for new USB devices
    sudo dmesg -w | while read -r line; do
        
        if echo "$line" | grep -q "New USB device found"; then
            
            # Extract the USB Topology Path (e.g., 1-14.6.2)
            # It's usually the third field in the bracketed dmesg output
            USB_PATH=$(echo "$line" | awk -F'usb ' '{print $2}' | awk -F':' '{print $1}')
            
            # Extract Vendor and Product IDs from the line
            VENDOR=$(echo "$line" | sed -n 's/.*idVendor=\([0-9a-f]*\).*/\1/p')
            PRODUCT=$(echo "$line" | sed -n 's/.*idProduct=\([0-9a-f]*\).*/\1/p')
            CURRENT_ID="$VENDOR:$PRODUCT"

            if [ "$CURRENT_ID" == "$ZCU_ID" ]; then
                echo "[DETECTED] ZCU104 Board"
                echo "           Parameter: --zcu104=$USB_PATH"
                echo "------------------------------------------------"
            
            elif [ "$CURRENT_ID" == "$SDWIRE_ID" ]; then
                # Use parameter expansion to remove the last suffix (e.g., .2)
                SD_HUB_PATH="''${USB_PATH%.*}"
                echo "[DETECTED] SDWire (FTDI Chip)"
                echo "           Raw Path:  $USB_PATH"
                echo "           Parameter: --sdwire=$SD_HUB_PATH"
                echo "------------------------------------------------"
            fi
        fi
    done
  '';

  start-all-fpga-jobs = pkgs.writeShellScriptBin "start-all-fpga-jobs" ''
    #!${pkgs.bash}/bin/bash
    set -euo pipefail

    echo "Starting FPGA-related systemd services (containing 'zcu' or 'vck')"

    # Get all system services containing zcu or vck, active or inactive
    services=$(sudo systemctl list-units --type=service --all --no-legend | awk '{print $1}' | grep -E 'zcu|vck' || true)

    if [[ -z "$services" ]]; then
      echo "No matching services found."
      exit 0
    fi

    echo "The following services will be started:"
    echo "$services" | sed 's/^/  * /'

    # Use xargs to pass the services to the start command.
    # The -r flag ensures systemctl isn't run if no services are found.
    echo "$services" | xargs -r sudo systemctl start

    echo "Start command sent."
  '';

  restart-all-fpga-jobs = pkgs.writeShellScriptBin "restart-all-fpga-jobs" ''
    #!${pkgs.bash}/bin/bash
    set -euo pipefail

    echo "Restarting FPGA-related systemd services (containing 'zcu' or 'vck')"

    # Get all system services containing zcu or vck, active or inactive
    services=$(sudo systemctl list-units --type=service --all --no-legend | awk '{print $1}' | grep -E 'zcu|vck' || true)

    if [[ -z "$services" ]]; then
      echo "No matching services found."
      exit 0
    fi

    echo "The following services will be restarted:"
    echo "$services" | sed 's/^/  * /'

    # Use xargs to pass the services to the restart command.
    # The -r flag ensures systemctl isn't run if no services are found.
    echo "$services" | xargs -r sudo systemctl restart

    echo "Restart command sent."
  '';

  stop-all-fpga-jobs = pkgs.writeShellScriptBin "stop-all-fpga-jobs" ''
    #!${pkgs.bash}/bin/bash
    set -euo pipefail

    STOP_FILE="/home/${user}/.fpga-boss-stop"
    echo "Creating stop file at $STOP_FILE"
    touch "$STOP_FILE"
    echo "fpga-boss instances will exit gracefully after their current job completes."
  '';

  resume-all-fpga-jobs = pkgs.writeShellScriptBin "resume-all-fpga-jobs" ''
    #!${pkgs.bash}/bin/bash
    set -euo pipefail

    STOP_FILE="/home/${user}/.fpga-boss-stop"
    if [[ -f "$STOP_FILE" ]]; then
      echo "Removing stop file at $STOP_FILE"
      rm "$STOP_FILE"
    fi

    # Trigger restart to ensure they start up again.
    ${pkgs.bash}/bin/bash "${restart-all-fpga-jobs}/bin/restart-all-fpga-jobs"
  '';
}
