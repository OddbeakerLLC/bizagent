# Mail verbs

Three commands, nothing else:

- `./v2 send <to> <topic> <subject line>` — send mail; pipe the body on stdin (optional)
- `./v2 read` — print the next inbox message and archive it
- `./v2 done <summary>` — finish the run

Filenames, routing, and the message format are handled for you. No flags, no YAML, no archive step.
