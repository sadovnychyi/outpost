PROJECT := sadovnychyi
ZONE := us-east1-b
INSTANCE := outpost
GCLOUD_FLAGS := --project=$(PROJECT) --billing-project=$(PROJECT)

.PHONY: create dns secrets deploy matrix agy ssh-iap tailscale-up logs

create:
	gcloud compute instances create $(INSTANCE) \
		$(GCLOUD_FLAGS) \
		--zone=$(ZONE) \
		--machine-type=e2-micro \
		--network-interface=network-tier=STANDARD,network=default \
		--boot-disk-size=30GB \
		--boot-disk-type=pd-standard \
		--image-family=debian-12 \
		--image-project=debian-cloud \
		--shielded-secure-boot \
		--shielded-vtpm \
		--shielded-integrity-monitoring \
		--no-service-account \
		--no-scopes \
		--metadata=enable-oslogin=TRUE \
		--metadata-from-file=startup-script=startup.sh

dns:
	@set -eu; \
	ip=$$(gcloud compute instances describe $(INSTANCE) $(GCLOUD_FLAGS) --zone=$(ZONE) --format='get(networkInterfaces[0].accessConfigs[0].natIP)'); \
	test -n "$$ip"; \
	body=$$(printf '{"type":"A","name":"%s","content":"%s","ttl":1,"proxied":false}' "$(INSTANCE).dmit.ro" "$$ip"); \
	id=$$(cf dns records list -q -z dmit.ro --name $(INSTANCE).dmit.ro --type A | jq -r '.[0].id // empty'); \
	if [ -n "$$id" ]; then \
		cf dns records edit "$$id" -z dmit.ro --body "$$body"; \
	else \
		cf dns records create -z dmit.ro --body "$$body"; \
	fi

secrets:
	@set -eu; \
	secret=$$(gcloud secrets versions access latest --secret=outpost-secrets $(GCLOUD_FLAGS)); \
	printf '%s' "$$secret" | jq -er .rclone_conf \
		| ssh sadovnychyi@$(INSTANCE).dmit.ro 'mkdir -p ~/.config/rclone && chmod 700 ~/.config/rclone && cat > ~/.config/rclone/rclone.conf && chmod 600 ~/.config/rclone/rclone.conf'; \
	printf '%s' "$$secret" | jq -er .sa_key \
		| ssh sadovnychyi@$(INSTANCE).dmit.ro 'cat > ~/.config/rclone/sa.json && chmod 600 ~/.config/rclone/sa.json'; \
	printf 'MONOBANK_TOKEN=%s\n' "$$(printf '%s' "$$secret" | jq -er .monobank_token)" \
		| ssh sadovnychyi@$(INSTANCE).dmit.ro 'cat > ~/.config/monobank.env && chmod 600 ~/.config/monobank.env'

deploy:
	ssh sadovnychyi@$(INSTANCE).dmit.ro 'mkdir -p ~/.local/bin ~/.config/systemd/user'
	scp monobank-sync.py sadovnychyi@$(INSTANCE).dmit.ro:~/.local/bin/monobank-sync
	scp systemd/monobank-sync.service systemd/monobank-sync.timer sadovnychyi@$(INSTANCE).dmit.ro:~/.config/systemd/user/
	ssh sadovnychyi@$(INSTANCE).dmit.ro 'chmod +x ~/.local/bin/monobank-sync && sudo loginctl enable-linger sadovnychyi && systemctl --user daemon-reload && systemctl --user enable --now monobank-sync.timer'

matrix:
	ssh sadovnychyi@$(INSTANCE).dmit.ro 'mkdir -p ~/.config/matrix ~/.config/systemd/user'
	scp matrix/tuwunel.toml sadovnychyi@$(INSTANCE).dmit.ro:~/.config/matrix/tuwunel.toml
	scp systemd/tuwunel.service systemd/mautrix@.service systemd/cloudflared.service sadovnychyi@$(INSTANCE).dmit.ro:~/.config/systemd/user/
	ssh sadovnychyi@$(INSTANCE).dmit.ro 'bash -s' < matrix/setup.sh

agy:
	ssh sadovnychyi@$(INSTANCE).dmit.ro 'mkdir -p ~/.config/systemd/user/antigravity-cli-daemon.service.d'
	scp systemd/antigravity-cli-daemon.service.d/limits.conf sadovnychyi@$(INSTANCE).dmit.ro:~/.config/systemd/user/antigravity-cli-daemon.service.d/
	ssh -t sadovnychyi@$(INSTANCE).dmit.ro 'set -eu; test -x ~/.local/bin/agy || curl -fsSL https://antigravity.google/cli/install.sh | bash; ~/.local/bin/agy login --status >/dev/null 2>&1 || ~/.local/bin/agy login --no-browser; sudo loginctl enable-linger sadovnychyi; ~/.local/bin/agy remote-control start --name $(INSTANCE); systemctl --user daemon-reload; systemctl --user restart antigravity-cli-daemon.service'

ssh-iap:
	gcloud compute ssh $(INSTANCE) \
		$(GCLOUD_FLAGS) \
		--zone=$(ZONE) \
		--tunnel-through-iap

tailscale-up:
	gcloud compute ssh $(INSTANCE) \
		$(GCLOUD_FLAGS) \
		--zone=$(ZONE) \
		--tunnel-through-iap \
		--command='sudo tailscale up --advertise-exit-node --ssh'

logs:
	gcloud compute ssh $(INSTANCE) \
		$(GCLOUD_FLAGS) \
		--zone=$(ZONE) \
		--tunnel-through-iap \
		--command='sudo journalctl -u google-startup-scripts -n 100 --no-pager'
