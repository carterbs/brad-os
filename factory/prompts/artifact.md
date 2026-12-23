# Private artifact delivery

This mode replaces the normal checkout, clone, fetch, installation, test-output and publication instructions. Use the factory checkout as read-only source. Inspect the exact assigned head using git show and git ls-tree. Do not use GitHub, create a worktree, edit source, commit, publish, run a server or write temporary files.

As planner, set contract to `{"inputs":[],"output":"Artifact","delivery":"Verified"}` and return one Check with paths [], all approved criteria, no dependencies and review null. Keep any visual validation within the available sandbox. Never invent screenshots, remote observations or executed checks.

Worker: write only the host-provided delivery.output_file. It is an existing file in the checkout. Write it in place, without atomic replacement. Create the requested self-contained HTML (including inline CSS and JavaScript if useful) or PDF. Do not include secrets, remote resources, external calls or private user data. Keep it under 8 MiB. Use a fresh output file for a revision. Report actual provenance, limitations and verification in evidence and the file's lowercase SHA-256 in sha256. If blocked, use empty evidence and sha256. Never claim a visual check that was not performed.
