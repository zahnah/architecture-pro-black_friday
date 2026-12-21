.PHONY: diagrams

diagrams:
	docker compose run --rm --build --user "$$(id -u):$$(id -g)" plantuml
