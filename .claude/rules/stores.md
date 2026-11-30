---
paths:
  - "lib/ssh/json_file.dart"
  - "lib/ssh/host.dart"
  - "lib/ssh/known_hosts.dart"
  - "lib/ssh/key_store.dart"
  - "lib/ssh/secret_store.dart"
  - "lib/app.dart"
  - "lib/ui/host_form_screen.dart"
  - "lib/herdr/ui/chat_details.dart"
---

# Stores

- Change stored data inside one `JsonFile.update` or `updateIf`, never
  read, await, write. A field another writer owns (`disconnected`) comes
  from the stored value.
- A failed save leaves the old key or password; an unreadable store is an
  error, never empty.
- The JSON files hold no secret: keys and passwords live only in the
  SecretStore.
