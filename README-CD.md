# Project 7 - Continuous Deployment

## Project Overview

### Goal

In Project 6, pushing a git tag made GitHub Actions build my site image and push it to DockerHub. This project finishes the pipeline: when that build succeeds, my EC2 server pulls the new image and restarts the site container on its own. A release is now just `git tag` + `git push`, and the live site updates without me logging in to the server.

### Tools and their roles

| Tool | Role |
| --- | --- |
| Git / GitHub | Stores the code. Pushing a `vX.Y.Z` tag starts the pipeline |
| GitHub Actions | Builds the image from the `Dockerfile` and pushes it to DockerHub (from Project 6) |
| DockerHub | Stores the image `tw0s41nt/project6-site` with tags `latest`, `1`, `1.2`, ... |
| GitHub webhook | Sends a signed `workflow_run` payload to my server when the workflow changes state |
| AWS EC2 (RHEL 10) | The production server that runs the site container |
| Docker | Runs the site as a container on the server |
| adnanh `webhook` | Small HTTP listener on port 9000. Checks each payload against my rules and runs the refresh script when they pass |
| `refresh.sh` | Stops and removes the old container, pulls `latest`, starts a new container |
| systemd | Runs `webhook` as a service so it starts on boot |

### Diagram

```mermaid
flowchart LR
    subgraph GH[GitHub]
        A[git push tag v1.2.0] --> B[GitHub Action<br/>build + push image]
        B --> C[Repo webhook<br/>workflow_run completed]
    end
    subgraph DH[DockerHub]
        D[(tw0s41nt/project6-site<br/>latest, 1, 1.2)]
    end
    subgraph AWS[AWS EC2 - 34.235.236.12]
        E[webhook service :9000<br/>checks signature + event] --> F[refresh.sh]
        F --> G[New trails-site container<br/>port 80]
    end
    B -- push image --> D
    C -- signed HTTP POST --> E
    F -- docker pull latest --> D
```

1. I push a tag like `v1.2.0` from my computer.
2. GitHub Actions builds the image and pushes it to DockerHub.
3. When the workflow run completes, GitHub sends a `workflow_run` payload signed with my shared secret to `http://34.235.236.12:9000/hooks/refresh-site`.
4. `webhook` checks the signature and that the run completed successfully, then runs `refresh.sh`.
5. `refresh.sh` pulls the new `latest` image and replaces the running container.

---

## Part 1 - Script a Refresh

### EC2 Instance Details

| Setting | Value |
| --- | --- |
| AMI | Red Hat Enterprise Linux 10 (HVM), SSD Volume Type - `ami-01126d0bab29817a7` (64-bit x86) |
| Instance type | `t2.medium` (2 vCPU, 4 GiB RAM) |
| Volume | 30 GiB gp3 |
| Elastic IP | `34.235.236.12` |
| Default user | `ec2-user` |

I attached an Elastic IP so the address in my GitHub webhook never changes, even when the lab stops and starts the instance.

### Security Group configuration

Security group `CD-server-sg`, inbound rules:

| Type | Port | Source | Why |
| --- | --- | --- | --- |
| SSH | 22 | `99.43.36.40/32` (my home IP) | So I can manage the server from home |
| SSH | 22 | `130.108.0.0/16` | So I can manage it from the Wright State network |
| HTTP | 80 | `0.0.0.0/0` | The site is public, so anyone can view it |
| Custom TCP | 9000 | `99.43.36.40/32` | So I can send test requests to the hook from home |
| Custom TCP | 9000 | `192.30.252.0/22` | GitHub webhook range |
| Custom TCP | 9000 | `185.199.108.0/22` | GitHub webhook range |
| Custom TCP | 9000 | `140.82.112.0/20` | GitHub webhook range |
| Custom TCP | 9000 | `143.55.64.0/20` | GitHub webhook range |
| Custom TCP | 9000 | `9.234.106.48/28` | GitHub webhook range |
| Custom TCP | 9000 | `9.234.98.160/28` | GitHub webhook range |
| Custom TCP | 9000 | `9.234.98.176/28` | GitHub webhook range |

The GitHub ranges come from the `hooks` list at https://api.github.com/meta. Only GitHub and I can reach the webhook port, and only I (and campus) can SSH in. The signature check in the hook is a second layer, in case someone inside those ranges sends a request.

### Docker Setup on the EC2 instance

RHEL ships with `podman`, and Docker isn't in the RHEL repositories, so I removed podman and added Docker's own repo:

```bash
sudo dnf remove -y podman
sudo dnf install -y dnf-plugins-core git tar
sudo dnf config-manager --add-repo https://download.docker.com/linux/rhel/docker-ce.repo
sudo dnf install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
sudo usermod -aG docker ec2-user     # run docker without sudo
sudo reboot
```

After the reboot, Docker starts on every boot because of `enable`:

```bash
sudo systemctl enable --now docker
```

**Additional dependencies:**

- `dnf-plugins-core` provides `dnf config-manager`, which adds the Docker repo.
- `git` is used to clone this repo onto the server. `tar` unpacks the webhook download.
- The Docker install also pulled in `iptables-nft` and a newer kernel with its modules. Docker failed to start until I rebooted into the new kernel.

**Confirming Docker works:**

```bash
docker --version          # Docker version 29.10.1
systemctl status docker   # active (running), enabled
docker run --rm hello-world
docker ps                 # works without sudo
```

### Testing on EC2 Instance

Pull the image from DockerHub:

```bash
docker pull tw0s41nt/project6-site:latest
```

Run it interactively first:

```bash
docker run -it --rm -p 80:80 tw0s41nt/project6-site:latest
```

Then run it the way it runs in production:

```bash
docker run -d --name trails-site --restart always -p 80:80 tw0s41nt/project6-site:latest
```

**`-it` vs `-d`:**

- `-it` attaches the container to my terminal, so Apache's access log prints live as I load pages. This is useful while testing. Ctrl+C stops it, and it also stops when the SSH session closes.
- `-d` runs it in the background. It keeps running after I log out, and with `--restart always` it comes back after a reboot.

Once testing is done I'd use `-d`, since the site has to stay up when nobody is logged in.

**Checking that the site is served:**

- `docker ps` shows `trails-site` with `0.0.0.0:80->80/tcp`.
- `curl -s localhost | head -5` on the server prints the top of `index.html`.
- `http://34.235.236.12` and `http://34.235.236.12/trails.html` load in a browser.

### Scripting Container Application Refresh

[`deployment/refresh.sh`](deployment/refresh.sh) does the following:

1. Stops and removes the container named `trails-site`. `|| true` keeps it from failing the first time, when no container exists yet.
2. Pulls `tw0s41nt/project6-site:latest`. If the pull fails, it exits without starting anything.
3. Starts a new container with `-d --restart always -p 80:80`, so it runs in the background and starts again whenever Docker starts.
4. Prints `docker ps` for that container, which shows up in the webhook logs.

The script lives in this repo. On the server I cloned the repo and linked the folder, so a `git pull` updates it:

```bash
git clone https://github.com/WSU-kduncan/ceg3120-cicd-rachedalvarez2-f26.git
ln -s ~/ceg3120-cicd-rachedalvarez2-f26/deployment ~/deployment
```

**Testing the script:**

```bash
docker ps                   # note the CONTAINER ID
~/deployment/refresh.sh
docker ps                   # new CONTAINER ID, created seconds ago
```

**Testing the restart policy:**

```bash
docker inspect --format '{{.HostConfig.RestartPolicy.Name}}' trails-site   # always
sudo reboot
uptime && docker ps         # container is back without me starting it
```

---

## Part 2 - Listen

### Configuring a webhook Listener on EC2 Instance

```bash
curl -LO https://github.com/adnanh/webhook/releases/latest/download/webhook-linux-amd64.tar.gz
tar xzf webhook-linux-amd64.tar.gz
sudo cp webhook-linux-amd64/webhook /usr/local/bin/
```

I used `cp` instead of `mv` so the file gets the normal SELinux label for `/usr/local/bin`. A file moved out of a home folder keeps its home label, and systemd won't run it.

**Verifying the install:**

```bash
webhook -version     # webhook version 2.8.3
```

**The hook definition file, [`deployment/hooks.json`](deployment/hooks.json).** It defines one hook with the id `refresh-site`, so its URL is `/hooks/refresh-site`. It runs `/home/ec2-user/deployment/refresh.sh` only when all five of these rules pass:

| Rule | Checks | Why |
| --- | --- | --- |
| `payload-hmac-sha256` | `X-Hub-Signature-256` matches an HMAC of the body made with my shared secret | Proves the request came from GitHub |
| `X-GitHub-Event` = `workflow_run` | The event type | Ignores pings and any other event |
| `action` = `completed` | The run has finished | Ignores the `requested` and `in_progress` deliveries |
| `workflow_run.conclusion` = `success` | The build worked | A failed build means no new image to pull |
| `workflow_run.name` = `Build and push site image` | It's my image workflow | Ignores any other workflow in the repo |

**Verifying the file was loaded.** Run it by hand, or check the service log:

```bash
webhook -hooks ~/deployment/hooks.json -verbose
```

The output includes `found 1 hook(s) in file`, `loaded: refresh-site` and `serving hooks on http://0.0.0.0:9000/hooks/{id}`.

**Verifying that payloads trigger it:**

- Watch the logs live:

  ```bash
  journalctl -u webhook -f
  ```

  Each request logs `incoming HTTP POST request from <IP>`. A request that fails a rule logs `didn't get triggered because the trigger rules were not satisfied`. A good one logs `refresh-site hook triggered successfully`, then `executing .../refresh.sh` and the script's output.
- In `docker ps`, after a triggered payload, the `CONTAINER ID` is new and `CREATED` says seconds ago. When a payload is rejected, the ID stays the same.

### Configure a webhook Service on EC2 Instance

**[`deployment/webhook.service`](deployment/webhook.service):**

**Enabling and starting it:**

```bash
sudo cp ~/deployment/webhook.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now webhook
systemctl status webhook 
```

**Verifying that the service catches payloads and runs the script:**

1. After a reboot, `systemctl status webhook` still shows `active (running)` with `loaded: refresh-site`.
2. I pushed a new tag. `journalctl -u webhook -f` showed `refresh-site hook triggered successfully` and the script's pull output.
3. `docker ps` showed a new container ID.

---

## Part 3 - Send a Payload

### Configuring a GitHub Webhook

In the repo, go to **Settings > Webhooks > Add webhook**:

| Field | Value |
| --- | --- |
| Payload URL | `http://34.235.236.12:9000/hooks/refresh-site` |
| Content type | `application/json` |
| Secret | The same secret as in `hooks.json` |
| Events | Let me select individual events > **Workflow runs** only |
| Active | Checked |

**Which event and why: Workflow runs.** GitHub sends a `workflow_run` payload when a workflow run is requested, when it's in progress, and when it's completed. My hook only acts on `completed` with `conclusion: success`. At that point the build-and-push step has finished, so the new image is already on DockerHub.

Other events I considered:

- **Push:** fires the moment the commit or tag reaches GitHub, before the Action has even started. The script would pull the old `latest`. Also, my workflow only builds on tags, so most pushes don't produce an image at all.
- **Workflow jobs:** works too, but it fires per job and per step state, so it's noisier than a single "run completed".
- **Releases / Create (tag):** both fire before the build is done, the same problem as push.

**Verifying a delivery.** On GitHub, go to **Settings > Webhooks > (the webhook) > Recent Deliveries**. Each delivery shows a green check, the event (`workflow_run.completed`), the request headers and body, and the response. A successful trigger returns `200` with `Signature and workflow checks passed, refreshing container`. On the server, the matching entry is in `journalctl -u webhook -f`.

**Validating that only GitHub can trigger it:**

- The security group only allows port 9000 from GitHub's hook ranges and my IP.
- The `payload-hmac-sha256` rule rejects anything without a valid `X-Hub-Signature-256` made with my secret. To prove it, I sent a perfect-looking payload with no signature:

  ```bash
  curl -i -X POST http://localhost:9000/hooks/refresh-site \
    -H "Content-Type: application/json" \
    -H "X-GitHub-Event: workflow_run" \
    -d '{"action":"completed","workflow_run":{"conclusion":"success","name":"Build and push site image"}}'
  ```

  The response was `Hook rules were not satisfied.`, the log showed the rules weren't satisfied, and the container ID didn't change.

### GitHub Webhooks vs. DockerHub Webhooks

| | GitHub webhook | DockerHub webhook |
| --- | --- | --- |
| What sends a payload | Repo events. I use `workflow_run`, sent when my Action is requested, in progress and completed | A new image tag pushed to the DockerHub repository |
| When, in my pipeline | `completed` arrives right after build-and-push finishes, so the image is ready | Right after the Action pushes the image, so it's also ready |
| Verifying the sender | Each payload is signed with HMAC-SHA256 using a shared secret (`X-Hub-Signature-256`), and the receiver recomputes and compares it | No signature or secret. The receiver can only rely on keeping the URL private and checking the payload's contents. DockerHub also expects a callback to `callback_url` to mark the delivery as successful |

**Which I'd use:** GitHub webhooks. Both fire at a point where the image is ready, but only GitHub's payloads can be verified. With DockerHub, anyone who learned the URL could make my server redeploy. GitHub's delivery history (with redeliver) also makes it easier to debug.

---

## Testing and Proof

### Instance and Security Group

The instance is running with Elastic IP `34.235.236.12`:

![Instance running](images/instance-running.png)

Its inbound rules include SSH, HTTP and port 9000 for GitHub and my IP:

![Security group inbound rules](images/security-group.png)

### Docker on the instance

Docker 29.10.1 is installed, and `docker ps` runs without sudo:

![docker version and docker ps](images/docker-install.png)

### Site from my image

`docker ps` shows my DockerHub image mapped to port 80, and the site loads at the instance's public IP:

![Site from image](images/site-from-image.png)

### Refresh script

`docker ps` before and after `refresh.sh` shows a new container ID running `latest`:

![Refresh script](images/refresh-script.png)

### Restart behavior

The restart policy is `always`, and after a reboot (`uptime` 0 min) the container came back on its own:

![Restart policy and reboot](images/restart-policy.png)

### Hook loaded

`webhook` loaded `hooks.json` and is serving `refresh-site` on port 9000:

![Hook loaded](images/hook-loaded.png)

### Service

`systemctl status webhook` shows the service active and enabled after a reboot:

![webhook service](images/webhook-service.png)

### Payload delivery

GitHub's Recent Deliveries shows the `workflow_run.completed` delivery returning 200:

![GitHub delivery](images/delivery-github.png)

The webhook log for the same delivery shows the hook triggering and `refresh.sh` pulling the new image:

![Delivery in webhook log](images/delivery-log.png)

### Negative test

An unsigned request gets `Hook rules were not satisfied.`, and the container ID doesn't change:

![Negative test](images/negative-test.png)

The webhook log shows the request was rejected:

![Negative test log](images/negative-test-log.png)

### End to end

Before pushing `v1.2.0`, the footer says Project 6 / Version 1.1, and the container is `a5098e0fdf78`:

![Before](images/end-to-end-before.png)

After the push, without logging in, the footer says Project 7 / Version 1.2, and the container is `dcbdca29ab01`:

![After](images/end-to-end-after.png)

---

## Resources

- [adnanh/webhook](https://github.com/adnanh/webhook) - downloading the release binary and running it with `-hooks` and `-verbose`
- [webhook - Hook Rules](https://github.com/adnanh/webhook/blob/master/docs/Hook-Rules.md) - the `and`, `match`, `value` and `payload-hmac-sha256` rule syntax
- [GitHub - Webhook events and payloads](https://docs.github.com/en/webhooks/webhook-events-and-payloads#workflow_run) - which fields the `workflow_run` payload has (`action`, `workflow_run.conclusion`, `workflow_run.name`)
- [GitHub - Validating webhook deliveries](https://docs.github.com/en/webhooks/using-webhooks/validating-webhook-deliveries) - how `X-Hub-Signature-256` is calculated
- [GitHub - Creating webhooks](https://docs.github.com/en/webhooks/using-webhooks/creating-webhooks) - setting up the repo webhook
- [GitHub - Viewing webhook deliveries](https://docs.github.com/en/webhooks/testing-and-troubleshooting-webhooks/viewing-webhook-deliveries) - checking Recent Deliveries
- [GitHub meta API](https://api.github.com/meta) - the `hooks` IP ranges for my security group
- [Docker - Install Docker Engine on RHEL](https://docs.docker.com/engine/install/rhel/) - adding the Docker repo and installing the packages
- [Docker - DockerHub webhooks](https://docs.docker.com/docker-hub/repos/manage/webhooks/) - DockerHub's webhook payload and callback, for the comparison
- [Docker - Start containers automatically](https://docs.docker.com/engine/containers/start-containers-automatically/) - restart policies
- [Linux Handbook - How to Create a systemd Service](https://linuxhandbook.com/create-systemd-services/) - the structure of the service file
- Claude (claude.ai, Anthropic) - Included my completed README and sent it to claude for restyling against the rubric to make sure it is clean.
