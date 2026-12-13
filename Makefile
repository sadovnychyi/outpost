PROJECT := sadovnychyi
ZONE := us-east1-b
INSTANCE := outpost
GCLOUD_FLAGS := --project=$(PROJECT) --billing-project=$(PROJECT)

.PHONY: create dns ssh-iap tailscale-up logs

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
