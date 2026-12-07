## Mail recipes — copy the pattern exactly

Every mail is ONE `./v2 send` command: a short quoted subject, then the body piped in after `<<'EOF'`. Example reply to hub:

```
./v2 send hub reply "tt baseline T4 ack" <<'EOF'
Task received. git status output: <paste the command output here>
EOF
```

- `"tt baseline T4 ack"` is the SUBJECT. Always quote it. A few words only.
- The lines between `<<'EOF'` and `EOF` are the BODY. All your content goes there. `EOF` must start its own line.
- WRONG: `./v2 send hub tt baseline T4 full` — unquoted words after the topic all become the subject and the body ships empty.
- WRONG: pasting report text into the subject argument. Subject = a few words; body = the actual content, inside the heredoc.
- Read mail with `./v2 read` (it archives automatically — no other archive step). Finish with `./v2 done "short summary"`.
