adding a user is three manual steps:

1. Drop the user's public key in `~/ansible-playbooks/pubkeys/<name>.pub`

2. Add a line to `users.yml` with a unique UID.

3. If they need a password, or sudo: true,
        generate a hash with `openssl passwd -6 `
        and add it as `'password_hash'` in single quotes.

4. Run sudo `./04-sync-users.sh.` to chech if all the users are in working order

5. 