# ILM-Appliance-Tools
Debian package with ILM appliance tools.

## Content of etc/ilm-ansible

Is created as [git submodule](https://www.vogella.com/tutorials/GitSubmodules/article.html).

### First time initialization
```sh
cd appliance-tools
git submodule add -b develop https://github.com/OmniTrustILM/ansible-role-ilm-branding.git etc/ilm-ansible/roles/branding
git submodule add -b develop https://github.com/OmniTrustILM/ansible-role-http-proxy.git etc/ilm-ansible/roles/http-proxy
git submodule add -b develop https://github.com/OmniTrustILM/ansible-role-postgres.git etc/ilm-ansible/roles/postgres
git submodule add -b develop https://github.com/OmniTrustILM/ansible-role-helm.git etc/ilm-ansible/roles/helm
git submodule add -b develop https://github.com/OmniTrustILM/ansible-role-rke2.git etc/ilm-ansible/roles/rke2
git submodule add -b develop https://github.com/OmniTrustILM/ansible-role-ilm.git etc/ilm-ansible/roles/ilm
```

### Update after checkout
```sh
cd appliance-tools
git submodule update --init --recursive
```

### Update after changes in submodules
```sh
cd appliance-tools
git submodule foreach 'git pull origin; \
  git checkout develop; \
  git reset --hard origin/develop; \
  git submodule update --recursive; \
  git clean -dfx'
```

### Change to your fork of submodule repository:
```sh
./switch-submodule-fork.sh fork rke2       # -> https://github.com/semik/ansible-role-rke2.git
./switch-submodule-fork.sh upstream        # all of them back to OmniTrustILM
./switch-submodule-fork.sh status          # what is configured right now
```
Under the hood that is `git submodule set-url`, where the path has to be typed
exactly as `etc/ilm-ansible/roles/rke2`, not `etc/ilm-ansible/roles/rke2/` &#128540;

The URL has to stay `https://`: that is what the CI runner and anyone without a
github account can clone. To push to your fork over ssh anyway, put this in
`~/.gitconfig` once:
```ini
[url "git@github.com:"]
	pushInsteadOf = https://github.com/
```
Fetching then uses the `https` URL as recorded in `.gitmodules`, while every
push is rewritten to ssh and goes out over your key. It changes the transport
only, not the owner, so pushing to your fork still means switching to it first.

### Check the submodules before opening a pull request:
```sh
./.github/verify-submodules.sh
```
This is what the `verify-pr` workflow runs. It reports any submodule that is
not on `https://github.com/`, that belongs to neither OmniTrustILM nor the
owner of this repository, or whose pinned commit is on no branch or tag of the
repository it names - the last one being how a fork leaks into a release
without the URL showing it.

### Check which files in `/etc/ilm-ansible/` have changed:
```sh
$ debsums -as ilm-appliance-tools 2>&1 |grep -v '\/etc\/ilm-ansible\/vars'
debsums: changed file /usr/bin/ilm-tui (from ilm-appliance-tools package)
debsums: changed file /etc/ilm-ansible/roles/ilm/tasks/main.yml (from ilm-appliance-tools package)
```

The directory `/etc/ilm-ansible/vars` is excluded because it is modified by user of the appliance.

## Passwords in `/etc/ilm-ansible/vars`

`ilm-tui` writes what is typed into its Database, Docker and Mail screens as a
single quoted YAML string, `'it''s #1'`, with `!unsafe` in front of a value
that holds `{{`, `{%` or `{#`. Do the same when editing the files by hand: an
unquoted `abc #1` is `abc` to YAML, `0x1F` a number, `yes` a boolean, and
Ansible runs `{{` as a template.

The registry and the mail password can be anything. The database password
can only consist of letters, digits and ``!#%&()*+,-./:<=>?@^_|~``, because
every component is handed it and builds its own connection string without
escaping:

- PgBouncer gets a `userlist.txt` in which the charts escape `"` and `\` the
  way Go does, not the way PgBouncer reads it,
- the auth service gets `...;Password=<password>;...`, which ends at a `;`,
- the connectors written in Go build `user=... password=<password> host=...`,
  which ends at a space - and takes the host name with it,
- Spring and Quarkus expand `${...}` in what they are given,
- Ansible before 2.19 takes a value starting with `[` or `{` for a list or a
  dictionary and hands `[1, 2]` to PostgreSQL where the charts get `[1,2]`.

The accepted characters were installed and found working with all components
of 2.20.0. The Database screen and the playbook refuse anything else, and
limit user and database name to letters, digits and underscores for the same
reason.

## Collecting information for support

```sh
sudo ilm-collect-support-info.sh              # /root/ilm-support-info-<host>-<timestamp>.tar.gz
sudo ilm-collect-support-info.sh -o /home/ilm # somewhere the ilm user can fetch it from
```

One archive with what support asks for first: versions, the configuration in
`/etc/ilm-ansible/vars` and what the playbook generated from it, the state of
RKE2, helm releases and pods, the database, disk, network and time, and the
logs - ansible, journal, kubelet, PostgreSQL and the pods, `--no-pod-logs`
leaves the current pod logs out. It only reads; the archive is the one thing
it writes.

Passwords, secrets, tokens and keys are masked on the way into the archive,
and every value masked in a configuration file is then scrubbed from
everything else, logs included. `keycloak.yml`, `cbom.yml`,
`docker-secret.yaml` and `ingress-tls.yaml` are only noted as present, private
key files are never read. Everything else - host names, addresses, logs - is
in there as it is.

`usr/bin/ilm-collect-support-info.sh` uses nothing else from this package on
purpose: the file alone can be copied to an appliance running an older
`ilm-appliance-tools` - anything from 2.17.0 on - and run there with `bash`.
It also understands the `czertainly` layout of 2.16.0 and older, and says in
`00-summary.txt` which layout, or which mix of the two, it found.


## Building package

```sh
./build-deb.sh
```

Final deb file is moved to current directory to be accessible in
GitHub actions.

## GitHub action configuration

### Secrets

`DEB_REPO_PUBLISH_TOKEN` - bearer token for the publish endpoint at
`https://<DEB_REPO_HOST>/publish` (the `deb-otilm` application on the lab10
cluster, see `kustomized-helmchart/apps/deb-otilm`). The same value lives in
the `deb-otilm-publish-token` Kubernetes secret there. The workflow POSTs the
built `.deb` with `dist=<branch>`; the server maps `main`/`master` to the
`stable` distribution and everything else to `develop`, then includes and
signs the package with reprepro.

### Repository Variables

`DEB_REPO_HOST` - hostname of the repository publish endpoint. Required, no
default (the publish step refuses to run without it): `deb.otilm.com` on the
org repository; forks set their test instance
(e.g. `semik-deb-otilm.lab.otilm.com`, see
`kustomized-helmchart/apps/semik-deb-otilm`) together with that instance's
`DEB_REPO_PUBLISH_TOKEN`.
