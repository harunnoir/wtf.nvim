NVIM ?= nvim
FILTER ?=

.PHONY: test helptags

test:
	@$(NVIM) --headless --clean -u NONE -l tests/run.lua $(if $(FILTER),"$(FILTER)")

helptags:
	@$(NVIM) --headless --clean -u NONE -c "helptags doc" -c "qa!"
