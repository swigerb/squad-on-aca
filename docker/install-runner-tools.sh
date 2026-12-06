#!/usr/bin/env bash
set -euo pipefail
apt-get update
apt-get install -y --no-install-recommends ca-certificates curl git jq ripgrep unzip openssh-client libicu72 libssl3
install -d /etc/apt/keyrings
curl -fsSLo /etc/apt/keyrings/githubcli.gpg https://cli.github.com/packages/githubcli-archive-keyring.gpg
curl -fsSLo /etc/apt/keyrings/microsoft.asc https://packages.microsoft.com/keys/microsoft.asc
echo 'deb [arch=amd64 signed-by=/etc/apt/keyrings/githubcli.gpg] https://cli.github.com/packages stable main' >/etc/apt/sources.list.d/gh.list
echo 'deb [arch=amd64 signed-by=/etc/apt/keyrings/microsoft.asc] https://packages.microsoft.com/repos/azure-cli/ bookworm main' >/etc/apt/sources.list.d/azure-cli.list
apt-get update
apt-get install -y --no-install-recommends gh azure-cli
apt-get clean
rm -rf /var/lib/apt/lists/*
curl -fsSLo /tmp/squad.tgz https://github.com/github/squad/releases/download/v2.0.0/squad-linux-x64.tar.gz
echo 'fc17a80671653c74d2acfb49e1e5d4139ffee14d16fb3698f3c0a48913d4806f  /tmp/squad.tgz' | sha256sum -c -
mkdir /opt/squad
tar -xzf /tmp/squad.tgz --strip-components=1 --no-same-owner -C /opt/squad
rm /tmp/squad.tgz
ln -s /opt/squad/squad /usr/local/bin/squad
ln -s /usr/share/dotnet/dotnet /usr/local/bin/dotnet
groupmod -n squad node
usermod -l squad -d /home/squad -m node
chown -R squad:squad /home/squad
install -d -o squad -g squad /workspace
