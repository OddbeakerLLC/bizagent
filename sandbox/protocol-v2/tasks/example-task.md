# Task: answer the inbox request

You are the agent for this run. Do the steps below in order.

First read your mail module once: `cat modules/mail.md` — it lists the only
three commands you need for mail.

Steps:

1. Run `./v2 read` — the inbox message names the topic to answer.
2. Write a one-paragraph answer to `work/answer.txt`.
3. Send it to hub: `./v2 send hub report "Answer ready" < work/answer.txt`
4. Finish: `./v2 done "answer sent"`

Includes: modules/mail.md, modules/work.md
