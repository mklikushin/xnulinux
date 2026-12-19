<!-- SPDX-License-Identifier: GPL-2.0-only -->
# xnu-runner images

`runner-vm.yml` boots its VMs from the image families `xnu-runner-arm64` (C4A) and `xnu-runner-x64` (C4) in the
`xnulinux-ci-canary` project. An image is Ubuntu 24.04 with the packages the Linux jobs install, the GitHub Actions
runner (checked against the release's SHA-256) and a passwordless-sudo `runner` user. Nothing starts at boot: each VM
gets its own startup script and single-use just-in-time runner config from `runner-vm.yml`.

To build a new one (as a project owner, not from CI):

```sh
P=xnulinux-ci-canary Z=us-central1-b
for a in arm64:c4a:ubuntu-2404-lts-arm64 x64:c4:ubuntu-2404-lts-amd64; do IFS=: read -r arch fam base <<<"$a"
  gcloud compute instances create xnu-runner-imgbuild-$arch --project=$P --zone=$Z --machine-type=$fam-standard-8 \
    --image-family=$base --image-project=ubuntu-os-cloud --boot-disk-type=hyperdisk-balanced --boot-disk-size=60GB \
    --subnet=runners-us-central1 --no-address --no-service-account --no-scopes --max-run-duration=60m \
    --instance-termination-action=DELETE --metadata-from-file=startup-script=.github/runner-image/setup.sh
done
# when each has powered off (setup.sh ends with poweroff):
gcloud compute images create xnu-runner-$arch-$(date -u +%Y%m%d-%H%M) --project=$P --source-disk=xnu-runner-imgbuild-$arch \
  --source-disk-zone=$Z --family=xnu-runner-$arch --storage-location=us-central1
```
