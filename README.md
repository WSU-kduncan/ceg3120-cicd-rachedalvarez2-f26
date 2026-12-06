# CEG3120 - CI/CD Pipeline

This repo holds a small static website (the Miami Valley Trails site) and the pipeline that builds and deploys it. Pushing a version tag builds a new Docker image, pushes it to DockerHub, and updates the live site on an AWS EC2 server automatically.

## What's in the repo

| Path | What it is |
| --- | --- |
| [`web-content/`](web-content/) | The website: `index.html`, `trails.html`, `style.css` |
| [`Dockerfile`](Dockerfile) | Builds an Apache httpd image with the site in it |
| [`.github/workflows/docker-ci.yml`](.github/workflows/docker-ci.yml) | GitHub Action that builds and pushes the image to DockerHub when a `v*.*.*` tag is pushed |
| [`deployment/`](deployment/) | Server-side deployment files: `refresh.sh` (replaces the running container), `hooks.json` (webhook rules) and `webhook.service` (systemd service) |
| [`images/`](images/) | Screenshots used in the READMEs |

## Documentation

- [README-CI.md](README-CI.md) - **Continuous Integration (Project 6).** Writing the Dockerfile, building and running the image locally, setting up DockerHub secrets, and the GitHub Action that turns git tags into versioned images on DockerHub.
- [README-CD.md](README-CD.md) - **Continuous Deployment (Project 7).** The EC2 server and security group, installing Docker on RHEL 10, the refresh script, the `webhook` listener and its systemd service, the GitHub webhook that triggers deploys, and screenshots proving the whole pipeline works.
