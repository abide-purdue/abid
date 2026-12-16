# AbideBot Bulk Message Deletion

## Question

should this command have these three arguments instead:  
limit (int, optional, max 200, default 20)  
before_message_link (string, optional)  
after_message_link (string, optional)

with more recent messages being deleted if limit is lower than number of messages between the after and before arguments

with "are you sure you want to delete {num_messages} messages in {channel}?" if num_messages >= 20

## Response

**Yes, I'd prefer this design for AbideBot.** Message links provide precise boundaries, eliminate date parsing and timezone ambiguity, and make the deletion behavior more predictable.

### Recommended arguments

| Argument | Type | Required | Default |
|---|---|---|---|
| `channel` | Channel | No | Current channel |
| `limit` | Integer (1–200) | No | 20 |
| `before_message_link` | String | No | Present |
| `after_message_link` | String | No | Beginning of channel |

### Expected behavior

| Arguments provided | Messages deleted |
|---|---|
| None | Latest 20 |
| `limit: 50` | Latest 50 |
| `before` | Latest 20 before specified message |
| `after` | Latest 20 after specified message |
| `before`, `after` | Latest 20 between specified messages |
| `before`, `after`, `limit: 100` | Latest 100 between specified messages |

I'd make both message boundaries **exclusive**, so neither referenced message gets deleted.

### Confirmation system

I like your threshold of 20, especially since it means the default invocation requires confirmation.

> Are you sure you want to delete **37 messages** in #general?
>
> This action cannot be undone.
>
> 🔴 **Delete**　⚪ **Cancel**

I'd implement the following:

- **0 messages:** Respond that no matching messages were found.
- **1–19 messages:** Delete immediately.
- **20–200 messages:** Require confirmation.
- **30-second timeout:** Automatically cancel.
- Only the invoking user can confirm.
- Store the selected message IDs before confirmation so newly arriving messages cannot accidentally be deleted.

### Additional validation

- Both message links must belong to the target channel and server.
- `after_message_id < before_message_id` when both are provided.
- Reject malformed message links.
- Recheck leader authorization upon confirmation.

### Registration

```ruby
command.channel :channel, 'Target channel', required: false

command.integer :limit, 'Maximum messages to delete (default 20)',
                required: false, min_value: 1, max_value: 200

command.string :before_message_link, 'Delete messages before this message',
               required: false

command.string :after_message_link, 'Delete messages after this message',
               required: false
```

One other thing I'd consider adding is an optional `include_pinned` boolean defaulting to `false`, particularly since Abide might have important announcements pinned.

**Overall, I'd go with your proposed design.** The 200-message cap also means you'll ordinarily need at most two history requests, assuming no additional filtering.
