# Contributing

Run `make test integration` with Go 1.25+, Make and Linux Docker. Run `make package` on a clean Linux amd64 checkout with Git, Bash and GNU tar. Include failure cases, upgrade impact and bilingual release notes. Keep credentials, data directories and production row images out of the repository.

For monitor or alert changes, run `promtool test rules tests/alerts.yml` from the source root. The tests check alert timing, labels and recovery with missing, delayed and unhealthy samples. Verified with Prometheus 3.13.5.
