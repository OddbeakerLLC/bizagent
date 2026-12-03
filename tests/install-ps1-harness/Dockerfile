# Harness image for tests/install-ps1-harness — pwsh + the harness files.
# The install.ps1 under test is mounted in at run time (see run.sh), never
# baked into the image, so the image only needs rebuilding when the harness
# itself changes.
FROM mcr.microsoft.com/powershell:ubuntu-24.04
COPY harness/ /harness/
WORKDIR /harness
ENTRYPOINT ["pwsh", "-NoProfile", "-File", "/harness/run-tests.ps1"]
