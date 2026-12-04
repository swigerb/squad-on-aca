# Digest-pinned so a rebuild cannot silently change the base; Dependabot (docker
# ecosystem, .github/dependabot.yml) proposes the next digest for review.
FROM node:24-bookworm-slim@sha256:f3690d9da7fcdea20facb2f14f08cbd0f6e442164d8b4bae44f11e850597b48f
ENV DEBIAN_FRONTEND=noninteractive \
    CI=true \
    COPILOT_AUTO_UPDATE=false \
    COPILOT_PKG_CACHE_HOME=/opt/copilot-pkg \
    SQUAD_MODE=smoke \
    WORKDIR=/workspace

# COPILOT_ALLOW_ALL is deliberately NOT set (issue #26, PRD #6). It is the
# environment form of `--allow-all-tools`, and baking it into the image meant
# blanket tool approval applied even to a session whose flags said otherwise --
# a control that could not be turned off from the outside. Tool permissions are
# now resolved per session by worker/lib/agent-policy.js and passed explicitly,
# so what a session is allowed to do is decided in one reviewable place.

# Which squad-hub to install, or whether to install it at all.
#
# THE INTEGRATION IS OPTIONAL AND MUST STAY OPTIONAL. A worker that never
# attaches to a hub is the normal case, and it must keep building and running
# when squad-hub is unavailable, unpublished, or simply unwanted. So:
#
#   SQUAD_HUB_SPEC=squad-hub@0.7.3  (default) install the pinned npm version
#   SQUAD_HUB_SPEC=none                       do not install it at all
#   SQUAD_HUB_SPEC=github:owner/repo#<sha>    install from an immutable git ref
#
# The default installs it because it costs one small dependency and means an
# operator can turn supervision on with two environment variables instead of a
# rebuild. `none` exists so that convenience never becomes a requirement: it
# builds a worker with no squad-hub in it, which behaves exactly as this image
# did before the integration existed.
#
# The git-ref form exists so integration work is not blocked on a publish --
# the hub and this worker change together, and requiring a trip through
# registry.npmjs.org to test a two-file change turns a ten-minute loop into a
# release. It is not a hole to smuggle a package through: whoever passes a
# build arg already controls the Dockerfile. Anything other than the default
# should be a SHA, never a branch, or the image is not reproducible.
#
# 0.4.1 WAS THE FLOOR, NOT THE PREFERENCE. It is where `hooks` arrived, which is
# what lets `watch` and `loop` be supervised at all -- those modes own their own
# loop and spawn Copilot themselves, so there is no single session to hand over.
# Everything below 0.4.0 is also deprecated on npm for security fixes, and 0.4.0
# itself crashes the daemon on its first heartbeat once hooks are installed.
# That floor still holds for 0.5.0 -- it is a strict superset of 0.4.1's
# `hooks`/`oneshot` surface, so nothing below changes on its account. 0.5.0 is
# now the DEFAULT, not merely an allowed upgrade, because of what squad-hub's
# web UI needed to keep up with worker-side changes already shipped here
# (issue #114's tracked list): approval buttons no longer render blank from an
# older device (#139), a watched session can be steered mid-run (#142), a
# queued steer is reported back as queued rather than silently dropped
# (#146/#147), and the command a card is asking to approve is shown on the
# card itself (#144). None of that is a worker-side behaviour change -- it is
# the hub becoming usable for the two modes (`watch`/`loop`) that this image
# can only ever supervise, never hand a single session to.
ARG SQUAD_HUB_SPEC=squad-hub@0.7.3

# Squad itself (issues #148, #163). Installed from the official upstream GitHub
# release, NOT from npm: the release is not available through the Microsoft npm
# proxy, and the standalone bundle is what upstream's own activation
# installs. The upstream repository moved from bradygaster/squad to
# github/squad; the old v1.0.1 asset URL now returns 404, so the bundle is
# downloaded from github/squad. The bundle carries the real
# @bradygaster/squad-cli and @bradygaster/squad-sdk 2.0.0 packages (built from
# source by upstream CI) plus its own Node runtime (22.23.4 for 2.0.0), under
# app/node_modules and runtime/.
#
# SUPPLY CHAIN. SQUAD_SHA256 is the value published in the release's
# SHA256SUMS.txt for squad-linux-x64.tar.gz, pinned here so the build never
# trusts whatever the URL serves on the day: `sha256sum -c` fails the RUN, and
# so the whole build, on any mismatch. The archive is downloaded to a file and
# checked BEFORE it is extracted -- never piped into a shell or into tar. The
# extracted tree is root-owned with every write bit stripped, so the runtime
# users (`squad`, `squad-identity`) can execute it but never change it, and
# nothing is fetched at runtime. Changing SQUAD_VERSION without the matching
# SQUAD_SHA256 fails the build; that is the point. scripts/validate.ps1 and
# worker/tests/test_squad_release_install.sh assert all of this.
#
# Keep in lockstep with .github/workflows/worker-tests.yml, which installs the
# SAME checksum-verified bundle so the real-SDK tests
# (test_memory_audit_pin_publication.sh, test_memory_audit_pin_rotation.sh)
# exercise exactly the squad-sdk this image ships.
ARG SQUAD_VERSION=2.0.0
ARG SQUAD_SHA256=fc17a80671653c74d2acfb49e1e5d4139ffee14d16fb3698f3c0a48913d4806f

# Copilot CLI (issue #169). Installed from the official github/copilot-cli
# GitHub release, NOT from npm, for the same reason as Squad above: the
# approved Microsoft npm proxy lags upstream (1.0.119 was released upstream
# while the proxy's newest version was still a 1.0.117 prerelease), and the
# standalone binary is the same CLI the npm package wraps. COPILOT_SHA256 is
# the value published in the release's SHA256SUMS.txt for
# copilot-linux-x64.tar.gz; a mismatch fails the build. The pin is independent
# of Squad/squad-hub and is re-verified against `copilot help permissions` and
# `copilot --help` whenever it changes: for 1.0.119 against 1.0.116, the only
# differences were wording for --disable-mcp-server matching and for session
# approvals surviving resume, neither of which this worker uses; deny still
# wins over every allow including --allow-all-tools, and --sync-session,
# --no-ask-user and --no-auto-update are unchanged.
ARG COPILOT_VERSION=1.0.119
ARG COPILOT_SHA256=196e9265e0cc37308c99b9286244833bdc82db572284595b2ff08969fa745fce

# OS SECURITY UPDATES AND THE CLIs (issue #159). The base digest is pinned, but
# Debian ships security fixes faster than the official node image is rebuilt:
# the 2026-12-02 scan of the 033ba4d worker (base digest current that day) found
# HIGH fixes for PAM, zstd and zlib in the Debian archive but not in the base.
# `apt-get upgrade` applies them at build time. gh and the Azure CLI are
# deliberately NOT version-pinned: no update bot tracks apt packages, and the
# Azure CLI bundles its own Python dependencies (cryptography, urllib3, ...),
# whose fixes arrive only in new CLI releases, so a pin would freeze known
# vulnerabilities. Where a fix is released before the CLI ships it, the overlay
# RUN further down raises that package to a hash-pinned floor (issue #189).
# Rebuilds take the current releases; scan the result as docs/security.md
# ("Worker image vulnerability scan") describes.
#
# UNUSED TOOLING IS REMOVED (issue #189). gnupg is needed only here, to dearmor
# the gh keyring and inside the Azure CLI installer, so it is purged once both
# are installed, together with everything only it pulled in (dirmngr,
# gpg-agent, libsqlite3-0, libreadline8, ...); apt's own signature check uses
# gpgv, which stays. Nothing in the worker uses ssh -- every clone is HTTPS
# (worker/entrypoint.sh) -- so openssh-client is not installed, and the purge
# names it too in case the base image ever ships it. Each removed package
# carried CRITICAL or HIGH scanner findings with no Debian fix.
RUN apt-get update \
    && apt-get upgrade -y --no-install-recommends \
    && apt-get install -y --no-install-recommends ca-certificates curl git gnupg \
    && mkdir -p /etc/apt/keyrings \
    && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg | gpg --dearmor -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends gh \
    && curl -sL https://aka.ms/InstallAzureCLIDeb | bash \
    && npm config set fetch-retries 5 \
    && npm config set fetch-retry-maxtimeout 120000 \
    # Neither Copilot CLI nor Squad is an npm install any more; see the
    # release-bundle RUNs below (COPILOT_VERSION / SQUAD_VERSION).
    # Record what was asked for, so a running container can be ASKED which
    # squad-hub it has rather than guessed at -- including "none".
    && printf '%s\n' "$SQUAD_HUB_SPEC" > /etc/squad-hub-spec \
    && if [ "$SQUAD_HUB_SPEC" = "none" ] || [ -z "$SQUAD_HUB_SPEC" ]; then \
         echo "squad-hub not installed (SQUAD_HUB_SPEC=none). Hub supervision will be unavailable in this image; every other mode is unaffected."; \
       else \
         npm install -g "$SQUAD_HUB_SPEC" \
         # Assert the installed squad-hub actually HAS the verb this image
         # depends on.
         #
         # worker/lib/squad-hub.sh calls `squad-hub oneshot`. Installing a
         # version that predates it does not fail the build, does not fail the
         # deploy, and does not fail until a supervised session reaches the
         # agent -- where the CLI prints its usage, exits 2, and the job dies
         # with "Supervised session failed (exit 2)" pointing at nothing in
         # particular. That happened once, with squad-hub@0.2.0, and cost a
         # full build-deploy-run cycle to see.
         #
         # It runs inside this branch, so it checks an override just as well as
         # the default -- and cannot make an image that opted OUT fail to build.
         && (squad-hub --help 2>&1 | grep -q 'squad-hub oneshot' \
             || (echo "FATAL: squad-hub '$SQUAD_HUB_SPEC' has no 'oneshot' verb, which worker/lib/squad-hub.sh requires. Install a version that has it, or build with SQUAD_HUB_SPEC=none to leave hub supervision out." >&2; exit 1)) \
         # The same check for the OTHER verb this image depends on. `hooks` is
         # what supervises `watch` and `loop`: those modes own their own loop and
         # spawn Copilot themselves, so there is no single session to hand over,
         # and without hooks a configured hub is simply never contacted. Caught
         # here for the same reason as above -- the alternative is a container
         # that runs perfectly and reports nothing, which is the defect this
         # replaces.
         && (squad-hub --help 2>&1 | grep -q 'squad-hub hooks' \
             || (echo "FATAL: squad-hub '$SQUAD_HUB_SPEC' has no 'hooks' verb, which worker/lib/squad-hub.sh needs to supervise watch and loop. Install 0.4.1 or later, or build with SQUAD_HUB_SPEC=none to leave hub supervision out." >&2; exit 1)); \
       fi \
    && useradd -m -s /bin/bash squad \
    # PC-2 (issue #86): a second, distinct, unprivileged user for the ONE mode
    # that ever holds the Azure managed identity (`ralph`; see
    # worker/entrypoint.sh's squad_drop_azure_identity). PC-1's live ACA
    # diagnostic (docs/security-report.md) measured this platform's same-uid
    # /proc/<pid>/environ read as POSSIBLE, so the identity-drop ordering is
    # no longer the only control: a Linux ptrace/DAC check on
    # /proc/<pid>/environ denies a cross-UID read regardless of hidepid, so
    # giving the identity-bearing process a UID distinct from every mode that
    # runs an agent against attacker-influenced input closes that gap. Not a
    # member of the `squad` group, and does not get one -- membership would
    # recreate exactly the same-UID-equivalent access this exists to remove.
    && useradd -m -s /bin/bash squad-identity \
    # /workspace is the one thing BOTH users must reach: every mode, including
    # ralph, unconditionally clones the repository into it near the top of
    # entrypoint.sh, before any mode dispatch. A shared group with the setgid
    # bit gives both users write access to that one shared, secret-free
    # directory tree without putting either user in the other's own group --
    # $HOME for each user (below) stays exclusive to that user alone.
    && groupadd squad-workers \
    && usermod -aG squad-workers squad \
    && usermod -aG squad-workers squad-identity \
    && mkdir -p /workspace \
    && chown root:squad-workers /workspace \
    && chmod 2775 /workspace \
    && chown -R squad:squad /home/squad \
    && chown -R squad-identity:squad-identity /home/squad-identity \
    && apt-get purge -y --auto-remove gnupg gpg openssh-client \
    # `hash -r`: this shell ran gpg above, and `command -v` would otherwise
    # report the remembered path of a binary that no longer exists.
    && hash -r \
    && ! command -v gpg \
    && ! command -v ssh \
    && command -v gpgv >/dev/null \
    && dpkg -s ca-certificates curl git gh azure-cli >/dev/null \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Squad from the checksum-verified release bundle (issue #148; see the
# SQUAD_VERSION/SQUAD_SHA256 comment above). Download to a file, verify, THEN
# extract -- `set -e` plus `&&` means a failed download, a checksum mismatch or
# a failed extraction each stops the build here. /opt/squad is a symlink to
# the versioned directory so the path tests and docs name stays stable across
# bumps.
RUN set -eu \
    && squad_tar="/tmp/squad-linux-x64.tar.gz" \
    && curl -fsSL --retry 5 --retry-delay 5 -o "$squad_tar" \
         "https://github.com/github/squad/releases/download/v${SQUAD_VERSION}/squad-linux-x64.tar.gz" \
    && echo "${SQUAD_SHA256}  ${squad_tar}" | sha256sum -c - \
    && mkdir -p "/opt/squad-${SQUAD_VERSION}" \
    && tar -xzf "$squad_tar" -C "/opt/squad-${SQUAD_VERSION}" --strip-components=1 --no-same-owner \
    && rm -f "$squad_tar" \
    && test -x "/opt/squad-${SQUAD_VERSION}/squad" \
    && test -f "/opt/squad-${SQUAD_VERSION}/BUNDLE-INFO.json" \
    && grep -q "\"squadVersion\": \"${SQUAD_VERSION}\"" "/opt/squad-${SQUAD_VERSION}/BUNDLE-INFO.json" \
    && chown -R root:root "/opt/squad-${SQUAD_VERSION}" \
    && chmod -R a-w "/opt/squad-${SQUAD_VERSION}" \
    && ln -sfn "/opt/squad-${SQUAD_VERSION}" /opt/squad \
    && ln -sfn /opt/squad/squad /usr/local/bin/squad \
    && test "$(squad --version 2>/dev/null | tr -d '[:space:]' | sed 's/^v//')" = "${SQUAD_VERSION}"

# Copilot CLI from the checksum-verified release binary (issue #169; see the
# COPILOT_VERSION/COPILOT_SHA256 comment above). Same shape as the Squad RUN:
# download to a file, verify, THEN extract; root-owned with every write bit
# stripped. COPILOT_AUTO_UPDATE=false (ENV above) keeps it from replacing
# itself at runtime, and the version check runs with --no-auto-update so the
# build proves the pinned binary, not a cached newer one, is what answers.
#
# The binary is a single-executable loader: on first run it unpacks its real
# JavaScript package (~330 MB) into a cache directory and runs it from there.
# Left to its default that cache is $HOME/.cache/copilot/pkg -- owned and
# writable by the runtime user, so an agent could edit the policy code a later
# Copilot run in the same container executes. COPILOT_PKG_CACHE_HOME (ENV
# above) is the loader's first-choice package location, so the package is
# unpacked HERE, at build time, as root, then made root-owned and read-only;
# at runtime the loader finds it complete and never writes to $HOME. Verified
# for 1.0.119: a planted ~/.cache/copilot/pkg and ~/.copilot/pkg (same version
# and a higher one) are ignored. worker/tests/image-smoke.sh asserts both.
RUN set -eu \
    && copilot_tar="/tmp/copilot-linux-x64.tar.gz" \
    && curl -fsSL --retry 5 --retry-delay 5 -o "$copilot_tar" \
         "https://github.com/github/copilot-cli/releases/download/v${COPILOT_VERSION}/copilot-linux-x64.tar.gz" \
    && echo "${COPILOT_SHA256}  ${copilot_tar}" | sha256sum -c - \
    && mkdir -p "/opt/copilot-${COPILOT_VERSION}" \
    && tar -xzf "$copilot_tar" -C "/opt/copilot-${COPILOT_VERSION}" --no-same-owner \
    && rm -f "$copilot_tar" \
    && test -x "/opt/copilot-${COPILOT_VERSION}/copilot" \
    && chown -R root:root "/opt/copilot-${COPILOT_VERSION}" \
    && chmod -R a-w "/opt/copilot-${COPILOT_VERSION}" \
    && ln -sfn "/opt/copilot-${COPILOT_VERSION}" /opt/copilot \
    && ln -sfn /opt/copilot/copilot /usr/local/bin/copilot \
    && test "$(copilot --no-auto-update --version 2>/dev/null | head -n 1)" = "GitHub Copilot CLI ${COPILOT_VERSION}." \
    && test -f "${COPILOT_PKG_CACHE_HOME}/pkg/linux-x64/${COPILOT_VERSION}/.extraction-complete" \
    && chown -R root:root "$COPILOT_PKG_CACHE_HOME" \
    && chmod -R a-w "$COPILOT_PKG_CACHE_HOME" \
    && rm -rf /root/.copilot /root/.cache/copilot

# SCANNER FIXES THE UPSTREAMS HAVE NOT SHIPPED YET (issue #189). Three trees in
# this image are owned by someone else's release -- the Azure CLI's private
# Python, the base image's npm, and the Squad release bundle -- and each was
# carrying a package with a released fix for a HIGH or CRITICAL finding. The
# helpers in worker/build/ raise exactly those packages to a pinned floor:
#   * every download is hash-locked (pip --require-hashes; sha512 for npm
#     tarballs, checked before extraction);
#   * an installed version already >= the floor is left alone, so a newer
#     upstream release turns each step into a no-op, never a downgrade;
#   * the build fails if a package moved, if `pip check` fails, or if any
#     dependency range on either side of a swapped npm package is unmet.
# Pins and the CVEs they fix: worker/build/az-python-overlay.txt and the
# arguments below (tar CVE-2026-140242; cross-spawn CVE-2026-137199). The
# Squad bundle is put back root-owned and read-only afterwards, exactly as its
# install RUN left it. The helpers are build-time only and are deleted here.
COPY --chown=root:root worker/build/az-python-overlay.py worker/build/az-python-overlay.txt worker/build/npm-package-overlay.sh /tmp/squad-build/
RUN /opt/az/bin/python3 /tmp/squad-build/az-python-overlay.py /tmp/squad-build/az-python-overlay.txt \
    && sh /tmp/squad-build/npm-package-overlay.sh "$(npm root -g)/npm/node_modules/tar" tar 7.5.24 \
         b68fcec6e0a4e4379538d7238ce0d3eda7a846ae4d20f3e57cf734b4d30bfb02e59dfeaee41709cfded4ba4bf7a53de3ce8ae416151ebf296402206bf99995db \
    && sh /tmp/squad-build/npm-package-overlay.sh "/opt/squad-${SQUAD_VERSION}/app/node_modules/cross-spawn" cross-spawn 7.1.2 \
         f013cadabfac2960bcb038a74702f0ac532ada55d3041c33618101f4b882ce77ccbab3a2e053af41f96add738b186f873dd3125697be93fb3debe02d0c43a03e \
    && chown -R root:root "/opt/squad-${SQUAD_VERSION}" \
    && chmod -R a-w "/opt/squad-${SQUAD_VERSION}" \
    && rm -rf /tmp/squad-build \
    && az version --output none \
    && npm --version >/dev/null \
    && test "$(squad --version 2>/dev/null | tr -d '[:space:]' | sed 's/^v//')" = "${SQUAD_VERSION}"

# BUILD CONTEXT IS THE REPOSITORY ROOT, not worker/. It has to be: the image
# must carry config/sandbox-classes.json, which lives outside worker/, and a
# COPY cannot reach above its context. scripts/deploy.ps1 therefore builds with
# `--file worker/Dockerfile <repoRoot>`; scripts/validate.ps1 asserts that,
# because building from worker/ would fail every COPY below.
#
# The catalog is the FIRST path catalogSearchPaths() looks in
# (<__dirname>/sandbox-classes.json). Without it, `squad-dispatch.js decide`
# inside the image exits 70 with reason "catalog-unavailable" -- which is what
# Ralph did on every run before this line existed. worker/tests/test_image_layout.sh
# derives its throwaway layout from these COPY lines, so deleting an entry here
# makes that suite fail rather than silently shipping a broken image.
#
# locate-manifest.js is the SHARED manifest-path decision. It is require()d by
# resolve-capability-route.js and executed as a CLI by
# squad-capability-preflight.sh. Removing it from this line does not degrade
# gracefully: the preflight refuses every session with exit 69 rather than
# reporting "no manifest present", because a Dockerfile edit that turned
# "unsafe path" into "no manifest" would be a fail-OPEN on a path-traversal
# boundary. scripts/validate.ps1's "every shipped require() target is shipped"
# check and worker/tests/test_manifest_path_corpus.sh both fail if it goes.
#
# squad-agent (issue #112) is the `--agent-cmd` worker/entrypoint.sh points
# `squad watch`/`squad loop` at, so that Squad never gets the chance to inject
# its own `--yolo` on their behalf. It is EXECUTED directly by `squad`, unlike
# agent-policy.js (required by node) or squad-policy.sh (sourced by
# entrypoint.sh), so it needs the same CRLF-strip and +x treatment below that
# every other directly-executed script in this image gets.
# SECURITY REVIEW F1 (security-review-112-113.md, CRITICAL, REJECTED #112):
# these two COPY lines used to read `--chown=squad:squad`. That left
# /usr/local/lib/squad-on-aca/squad-agent OWNED by the exact unprivileged user
# `squad` that worker/entrypoint.sh drops watch/loop to -- so the agent could
# overwrite its own `--agent-cmd` leash with no `chmod`/`chown` needed (it
# already owned the file), and `squad watch`/`squad loop` re-exec that path on
# EVERY spawn for the life of the container. The path is outside `.squad/`, so
# no governance manifest, hash, or detector ever sees the rewrite. `squad` is
# in neither the `root` user nor the `root` group, so chown=root:root alone
# already drops squad to "other" (no write bit via the chmod pass below); the
# explicit `chmod -R a-w` after it is belt-and-suspenders so this holds even if
# a future COPY/RUN edit here accidentally reintroduces an owner- or group-
# writable file. The thing being protected (`copilot`, installed from its
# release binary as root, a few RUN steps above) is already root-owned; nothing
# executed on its behalf may be weaker than that. Every RUN in this Dockerfile
# runs as root (there is no USER instruction until the runtime drop inside
# entrypoint.sh), so chown=root:root here, and the root-run sed/chmod pass
# below, both still work exactly as before -- only the final ownership and
# writability of what ships changes. worker/tests/test_image_layout.sh asserts
# chown=root:root on both COPY lines and that the final RUN strips every write
# bit under both destinations.
COPY --chown=root:root worker/entrypoint.sh /usr/local/bin/squad-on-aca
COPY --chown=root:root worker/squad-agent worker/lib/squad-capability-preflight.sh worker/lib/squad-token-preflight.sh worker/lib/squad-credentials.sh worker/lib/squad-push.sh worker/lib/squad-pr-content.sh worker/lib/squad-signal-forwarding.sh worker/lib/squad-deadline.sh worker/lib/squad-git-credential-helper.sh worker/lib/parse-capabilities.js worker/lib/locate-manifest.js worker/lib/resolve-capability-route.js worker/lib/dispatch-decision.js worker/lib/dispatch-lease.js worker/lib/dispatch-inputs.js worker/lib/squad-dispatch.js worker/lib/ralph-dispatch.sh worker/lib/aca-job-rest.sh worker/lib/aca-job-rest.js worker/lib/git-checkout.sh worker/lib/agent-policy.js worker/lib/squad-policy.sh worker/lib/squad-hub.sh worker/lib/proc-isolation-probe.sh config/sandbox-classes.json /usr/local/lib/squad-on-aca/
COPY --chown=root:root worker/telemetry/package.json worker/telemetry/package-lock.json /usr/local/lib/squad-on-aca/telemetry/
RUN sed -i 's/\r$//' /usr/local/bin/squad-on-aca /usr/local/lib/squad-on-aca/squad-agent /usr/local/lib/squad-on-aca/squad-capability-preflight.sh /usr/local/lib/squad-on-aca/squad-token-preflight.sh /usr/local/lib/squad-on-aca/squad-credentials.sh /usr/local/lib/squad-on-aca/squad-push.sh /usr/local/lib/squad-on-aca/squad-pr-content.sh /usr/local/lib/squad-on-aca/squad-signal-forwarding.sh /usr/local/lib/squad-on-aca/squad-deadline.sh /usr/local/lib/squad-on-aca/squad-git-credential-helper.sh /usr/local/lib/squad-on-aca/ralph-dispatch.sh /usr/local/lib/squad-on-aca/aca-job-rest.sh /usr/local/lib/squad-on-aca/git-checkout.sh /usr/local/lib/squad-on-aca/squad-policy.sh /usr/local/lib/squad-on-aca/squad-hub.sh /usr/local/lib/squad-on-aca/proc-isolation-probe.sh \
    && chmod +x /usr/local/bin/squad-on-aca /usr/local/lib/squad-on-aca/squad-agent /usr/local/lib/squad-on-aca/squad-capability-preflight.sh /usr/local/lib/squad-on-aca/squad-token-preflight.sh /usr/local/lib/squad-on-aca/squad-git-credential-helper.sh /usr/local/lib/squad-on-aca/proc-isolation-probe.sh \
    # F1 fix, continued: strip every write bit under both destinations, for
    # EVERY shipped file -- not just the ones chmod +x'd above. This also
    # covers config/sandbox-classes.json and the node modules (agent-policy.js,
    # squad-dispatch.js, ...) that are read by `node`/`require()` rather than
    # exec'd directly: those were equally squad-writable before this fix, and
    # a review recommendation (lower urgency, since they are consumed once at
    # container start rather than re-exec'd per agent spawn) asked for the same
    # treatment. 0555/0444 (whatever chmod +x above left as the base) with the
    # write bit removed, owned by root: readable and, where applicable,
    # executable by `squad`, writable by nobody at runtime.
    && chmod -R a-w /usr/local/lib/squad-on-aca /usr/local/bin/squad-on-aca

# PC-2 (issue #86): this image's default runtime user is intentionally left
# as root (no trailing USER instruction). worker/entrypoint.sh's own FIRST
# executable action -- before any credential, any child process, or any line
# of user-influenced input is ever touched -- drops to the correct
# unprivileged user for the mode that is about to run (`squad-identity` for
# `ralph`, `squad` for everything else) via `exec runuser`, which replaces
# this process outright. Nothing after that point, in any mode, ever runs as
# root. worker/tests/test_uid_separation.sh asserts the drop happens, and
# that it happens first.
WORKDIR /workspace
ENTRYPOINT ["/usr/local/bin/squad-on-aca"]
