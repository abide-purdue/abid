class Messenger < Bot
  # The Discord server this bot manages, matched by the Server row's name.
  ABIDE_SERVER_NAME = 'Abide'.freeze

  # Most messages one /purge group can delete.
  PURGE_GROUP_MAX = 200

  attr_reader :bot, :map, :token

  # Messenger inherits from Bot but is *constructed by* Bot#initialize, so it
  # deliberately never calls super — which left every Messenger with @scheduler
  # nil while still inheriting Bot#bot_schedule. Bot#initialize assigns this
  # once the scheduler exists.
  attr_accessor :scheduler

  # @param bot token [String]
  def initialize(token)
    @token = token
    @map = Map.new
    # server_message_reactions (1 << 10) is required for reaction_add /
    # reaction_remove to fire at all — without it the handlers register and
    # silently never run. It is unprivileged, so no developer-portal change.
    #
    @bot = Discordrb::Commands::CommandBot.new token: @token, prefix: "!",
                                               intents: gateway_intents,
                                               ignore_bots: true
    @bot.init_cache
    register_commands
    set_button_handlers
    set_modal_handlers
    set_commands
    set_event_handlers
    at_exit do
      @bot.stop
    end
  end

  # DM any user. Returns false rather than raising when Discord refuses —
  # "cannot send messages to this user" (code 50007) is a normal outcome when
  # someone has DMs closed, not an error worth taking a job down for.
  #
  # @param user [User]
  # @param message [String]
  # @return [Boolean] whether it was delivered
  def dm_user(user, message)
    return false if user&.discord_id.blank?

    @bot.user(user.discord_id).dm(message)
    true
  rescue StandardError => e
    warn "DM to #{user.display_name} failed: #{e.class}: #{e.message}"
    false
  end

  # Replaces the old hardcoded dm_ian/dm_alan, which looked up a user by the
  # literal name 'ian' and raised NoMethodError on nil if no such row existed.
  #
  # @param message [String]
  def dm_leaders(message)
    User.leaders.find_each { |leader| dm_user(leader, message) }
  end

  # @param server id [Integer]
  # @return array of roles [Array<Discordrb::Role>]
  def get_all_roles(server)
    @bot.server(server).roles
  end

  # @param background [true, false]
  def run(background=true)
    @bot.run(background)
    true
  end

  # @param channel id [Discordrb::Channel, String, Integer]
  # @param message [String]
  # @param tts [true, false]
  # @param embeds [Hash, Discordrb::Webhooks::Embed, Array<Hash>, Array<Discordrb::Webhooks::Embed> nil]
  # @param attachments [Array<File>]
  # @param allowed_mentions [Hash, Discordrb::AllowedMentions, false, nil]
  # @param message_reference [Hash, Discordrb::AllowedMentions, false, nil]
  # @param components [View, Array<Hash>]
  # @param timeout [Float, nil]
  # @returns [Discordrb::Message]
  def send(channel, message, tts:false, embeds:nil, attachments:nil, allowed_mentions:false, message_reference:nil, components:nil, timeout:nil)
    @bot.send(channel, message, tts: tts, embeds: embeds, attachments: attachments, allowed_mentions: allowed_mentions, message_reference: message_reference, components: components, timeout: timeout)
  end

  private

  # server_messages, server_members and server_message_reactions are all
  # unprivileged. MESSAGE_CONTENT is not — and it is only requested when a
  # snipes channel is configured, because a bot that asks for a privileged
  # intent the developer portal has not granted is refused at connect: the
  # whole bot, rides included, would be down. Enabling snipes is therefore a
  # deliberate two-step (portal toggle, then `rake snipes:channel` + restart),
  # and merged code with the feature dormant behaves exactly as before.
  #
  # Snipes::Enforcer rescues its own DB access, so a fresh database with no
  # channels table yet simply means "not enabled".
  def gateway_intents
    intents = [:server_messages, :server_members, :server_message_reactions]
    if Snipes::Enforcer.enabled?
      warn 'snipes channel configured — requesting the Message Content intent (must be enabled in the developer portal)'
      intents << Snipes::Enforcer::MESSAGE_CONTENT_INTENT
    end
    intents
  end

  def register_commands
    bot.register_application_command(:event, 'event commands') do |event_cmd|
      event_cmd.subcommand(:create, 'create a new event')
    end

    # Guild-scoped so it appears instantly rather than waiting on Discord's
    # global command propagation. Falls back to a global command when the
    # server has not been seeded yet — this used to be
    # `Server.find_by(name: 'Abide').discord_id`, which killed the whole boot
    # with a NoMethodError on a fresh database.
    abide = Server.find_by(name: ABIDE_SERVER_NAME)
    warn "no '#{ABIDE_SERVER_NAME}' server row — run `rake db:seed` first" if abide.nil?

    if abide
      bot.register_application_command(:send, 'have abide bot say something', server_id: abide.discord_id) do |command|
        command.string :message, 'The message to send', required: true
        command.channel :channel, 'The destination channel', required: true, types: [0]
      end
      bot.register_application_command(:reply, 'have abide bot reply to something', server_id: abide.discord_id) do |command|
        command.string :message, 'The message to send', required: true
        command.string :message_link, 'The URL link to the message to be replied to', required: true
        command.boolean :ping, 'Whether to ping the author or not; default is true', required: false
      end
      bot.register_application_command(:login, 'send a login code', server_id: abide.discord_id)
      bot.register_application_command(:'toggle-sniping', 'opt out of being sniped, or back in', server_id: abide.discord_id)
    else
      bot.register_application_command(:send, 'have abide bot say something') do |command|
        command.string :message, 'The message to send', required: true
        command.channel :channel, 'The destination channel', required: true, types: [0]
      end
      bot.register_application_command(:reply, 'have abide bot reply to something') do |command|
        command.string :message, 'The message to send', required: true
        command.string :message_link, 'The URL link to the message to be replied to', required: true
        command.boolean :ping, 'Whether to ping the author or not; default is true', required: false
      end
      bot.register_application_command(:login, 'send a login code')
      bot.register_application_command(:'toggle-sniping', 'opt out of being sniped, or back in')
    end

    # /purge single and /purge group. Guild-scoped like the others when the
    # Abide server row exists.
    purge_scope = abide ? { server_id: abide.discord_id } : {}
    bot.register_application_command(:purge, 'delete messages', **purge_scope) do |purge_cmd|
      purge_cmd.subcommand(:single, 'delete one message') do |sub|
        sub.string :message_link, 'The URL link to the message to delete', required: true
      end
      purge_cmd.subcommand(:group, 'delete a group of messages') do |sub|
        sub.channel :channel, 'Target channel; defaults to the channel in the message links, else the current channel', required: false, types: [0]
        sub.integer :limit, "Maximum messages to delete (default 20, or max after a link alone; max #{PURGE_GROUP_MAX})",
                    required: false, min_value: 1, max_value: PURGE_GROUP_MAX, autocomplete: true
        sub.string :before_message_link, 'Delete messages before this message', required: false
        sub.string :after_message_link, 'Delete messages after this message', required: false
        sub.boolean :include_pinned, 'Also delete pinned messages; default is false', required: false
      end
    end
  end

  def set_commands
    bot.command :user do |event|
      event.user.name
    end

    bot.application_command(:event).subcommand(:create) do |event|
      next event.respond(content: 'You are not allowed to do that!') unless User.find_by(discord_id: event.user.id)&.leader
      event_create_message event
    end

    bot.application_command(:send) do |event|
      sender = User.find_by(discord_id: event.user.id)

      next event.respond(content: 'You are not able to make AbideBot send messages! Maybe a subscription?', ephemeral: true) unless sender&.leader

      message = event.options[:message] || event.options['message']
      channel_id = event.options[:channel] || event.options['channel']

      channel = bot.channel(channel_id.to_i)
      next event.respond(content: 'Channel not found!', ephemeral: true) unless channel && channel.server == event.server

      channel.send_message(message)
      event.respond content: "Message \"#{message}\" sent to channel <\##{channel_id}>", ephemeral: true
    end

    bot.application_command(:reply) do |event|
      sender = User.find_by(discord_id: event.user.id)

      next event.respond(content: 'You are not able to make AbideBot reply to messages! Maybe a subscription?', ephemeral: true) unless sender&.leader

      message = event.options[:message] || event.options['message']
      reply_to_message_link = event.options[:message_link] || event.options['message_link']
      ping = event.options['ping'].nil? ? event.options[:ping] : event.options['ping']
      ping = true if ping.nil?

      channel_id, replied_message_id = reply_to_message_link.split('/').last(2).map { |x| x.to_i } # (&:to_i)

      channel = bot.channel(channel_id)
      next event.respond(content: 'Channel not found!', ephemeral: true) unless channel && channel.server == event.server

      replied_message = channel&.load_message(replied_message_id)
      next event.respond(content: 'Message not found!', ephemeral: true) unless replied_message

      replied_message_content = replied_message.content
      replied_message.reply!(message, mention_user: ping)
      event.respond content: "Message \"#{message}\" sent to channel <\##{channel_id}> replying to message \"#{replied_message_content}\"", ephemeral: true
    end

    bot.application_command(:purge).subcommand(:single) do |event|
      sender = User.find_by(discord_id: event.user.id)

      next event.respond(content: 'You are not able to delete messages!', ephemeral: true) unless sender&.leader

      message_link = event.options[:message_link] || event.options['message_link']

      channel_id, message_id = message_link.split('/').last(2).map { |x| x.to_i } # (&:to_i)

      # channel = event.server.channels.find { |c| c.id == channel_id }
      channel = bot.channel(channel_id)
      next event.respond(content: 'Channel not found!', ephemeral: true) unless channel && channel.server == event.server

      message = channel&.load_message(message_id)
      next event.respond(content: 'Message not found!', ephemeral: true) unless message

      message_content = message.content
      message&.delete
      event.respond content: "Message \"#{message_content}\" from channel <\##{channel_id}> has been deleted", ephemeral: true
    end

    # Suggests "max" for /purge group's limit, plus whatever number is being
    # typed so plain numbers can still be picked.
    bot.autocomplete(:limit, command_name: :purge, subcommand: :group) do |event|
      typed = (event.options['limit'] || event.options[:limit]).to_s.strip
      choices = {}
      choices[typed] = typed.to_i if typed.match?(/\A\d+\z/) && typed.to_i.between?(1, PURGE_GROUP_MAX)
      choices["max (#{PURGE_GROUP_MAX})"] = PURGE_GROUP_MAX
      event.respond(choices: choices)
    end

    bot.application_command(:purge).subcommand(:group) do |event|
      sender = User.find_by(discord_id: event.user.id)
      next event.respond(content: 'You are not able to delete message groups!', ephemeral: true) unless sender&.leader

      option = ->(name) { event.options[name.to_s] || event.options[name] }

      # Arguments: channel (default: the channel in the message links, or
      # else the channel this command is run in), limit 1–PURGE_GROUP_MAX
      # (default 20; PURGE_GROUP_MAX when only after_message_link is given, so
      # "everything after this message" works without a limit — in that case
      # the oldest messages after the link go first),
      # before_message_link / after_message_link (both exclusive), and an
      # optional include_pinned (default false) so announcements survive.
      channel_id = option.call(:channel)
      before_link = option.call(:before_message_link)
      after_link = option.call(:after_message_link)
      include_pinned = option.call(:include_pinned) == true
      default_limit = after_link && !before_link ? PURGE_GROUP_MAX : 20
      limit = (option.call(:limit) || default_limit).to_i

      unless limit.between?(1, PURGE_GROUP_MAX)
        next event.respond(content: "Limit must be between 1 and #{PURGE_GROUP_MAX}.", ephemeral: true)
      end

      # Accepts discord.com / ptb. / canary. / discordapp.com links. Returns
      # [channel_id, message_id], or an error string to show the user.
      link_pattern = %r{\Ahttps?://(?:(?:ptb|canary)\.)?discord(?:app)?\.com/channels/(\d+)/(\d+)/(\d+)/?\z}
      parse_link = lambda do |link, name|
        match = link_pattern.match(link.to_s.strip)
        next "`#{name}` is not a valid message link." unless match

        guild_id, link_channel_id, message_id = match.captures.map(&:to_i)
        next "`#{name}` must point to a message in this server." unless guild_id == event.server.id

        [link_channel_id, message_id]
      end

      before = before_link && parse_link.call(before_link, 'before_message_link')
      next event.respond(content: before, ephemeral: true) if before.is_a?(String)

      after = after_link && parse_link.call(after_link, 'after_message_link')
      next event.respond(content: after, ephemeral: true) if after.is_a?(String)

      before_channel_id, before_id = before
      after_channel_id, after_id = after

      # An explicit channel wins and every link has to be inside it. Without
      # one, the links decide the channel (and must agree with each other);
      # with no links either, it's the channel the command was run in.
      if channel_id
        target_channel_id = channel_id.to_i
        mismatched = { 'before_message_link' => before_channel_id, 'after_message_link' => after_channel_id }
                     .find { |_, link_channel_id| link_channel_id && link_channel_id != target_channel_id }&.first
        next event.respond(content: "`#{mismatched}` must point to a message in <##{target_channel_id}>.", ephemeral: true) if mismatched
      elsif before_channel_id && after_channel_id && before_channel_id != after_channel_id
        next event.respond(content: '`before_message_link` and `after_message_link` must point to messages in the same channel.', ephemeral: true)
      else
        target_channel_id = before_channel_id || after_channel_id || event.channel.id
      end

      channel = bot.channel(target_channel_id)
      next event.respond(content: 'Channel not found!', ephemeral: true) unless channel && channel.server == event.server

      if before_id && after_id && after_id >= before_id
        next event.respond(content: '`after_message_link` must point to an earlier message than `before_message_link`.', ephemeral: true)
      end

      # Fetching history can outlast Discord's 3-second response window.
      event.defer(ephemeral: true)

      # Which end of the range to take when it holds more than `limit`:
      # - only after_message_link: the *oldest* messages right after it,
      #   walking forward with Discord's `after` parameter;
      # - otherwise: the *latest* messages, walking backwards from `before`
      #   (or the present) and using `after` only as a stopping point.
      # The ids are fixed here, before confirmation, so anything posted while
      # the prompt is open can never be swept up.
      forward = after_id && !before_id
      targets = []
      cursor = forward ? after_id : before_id
      reached_after = false
      history_failed = false
      10.times do # bounds the walk when skipping lots of pinned messages
        page = begin
          forward ? channel.history(100, nil, cursor) : channel.history(100, cursor)
        rescue StandardError => e
          warn "purge group: reading history of #{channel.id} failed: #{e.class}: #{e.message}"
          history_failed = true
          break
        end
        break if page.empty?

        # Discord returns pages newest-first either way; sort explicitly so the
        # walk order never depends on that.
        page = forward ? page.sort_by(&:id) : page.sort_by(&:id).reverse

        page.each do |message|
          if !forward && after_id && message.id <= after_id
            reached_after = true
            break
          end
          next if message.pinned? && !include_pinned

          targets << message
          break if targets.size >= limit
        end

        break if reached_after || targets.size >= limit || page.size < 100

        cursor = page.last.id
      end

      next event.edit_response(content: "AbideBot couldn't read the history of <##{channel.id}>.") if history_failed

      count = targets.size
      plural = ->(n) { "#{n} message#{'s' unless n == 1}" }

      next event.edit_response(content: "No matching messages found in <##{channel.id}>.") if count.zero?

      purge = lambda do
        # Bulk delete only accepts 2–100 messages younger than 14 days; the
        # rest have to go one at a time. The 5-minute margin keeps messages
        # right at the cutoff from being refused mid-request.
        two_weeks_ago = Discordrb::IDObject.synthesise(Time.now - (14 * 24 * 60 * 60) + (5 * 60))
        recent, old = targets.map(&:id).partition { |id| id > two_weeks_ago }
        deleted = 0
        failed = 0

        recent.each_slice(100) do |ids|
          if ids.size == 1
            old.concat(ids)
          else
            begin
              deleted += channel.delete_messages(ids, true)
            rescue StandardError => e
              warn "purge group: bulk delete in #{channel.id} failed: #{e.class}: #{e.message}"
              failed += ids.size
            end
          end
        end

        old.each do |id|
          Discordrb::API::Channel.delete_message(bot.token, channel.id, id)
          deleted += 1
        rescue Discordrb::Errors::UnknownMessage
          # Already gone — nothing to do.
        rescue StandardError => e
          warn "purge group: deleting #{id} in #{channel.id} failed: #{e.class}: #{e.message}"
          failed += 1
        end

        result = "#{plural.call(deleted)} from <##{channel.id}> #{deleted == 1 ? 'has' : 'have'} been deleted."
        result += " #{plural.call(failed)} could not be deleted (check AbideBot's Manage Messages permission)." if failed.positive?
        result
      end

      next event.edit_response(content: purge.call) if count < 20

      # 20+ messages: ask first. Unique ids keep concurrent prompts apart.
      nonce = event.interaction.id.to_s
      confirm_id = "purge_group_confirm_#{nonce}"
      cancel_id = "purge_group_cancel_#{nonce}"

      event.edit_response(content: "Are you sure you want to delete **#{plural.call(count)}** in <##{channel.id}>?\nThis action cannot be undone.") do |_, view|
        view.row do |row|
          row.button label: 'Delete', style: :danger, custom_id: confirm_id
          row.button label: 'Cancel', style: :secondary, custom_id: cancel_id
        end
      end

      # The prompt is ephemeral so only the invoker should ever see it, but
      # check anyway. add_await! hands back the last event it saw even when the
      # block rejected it, so the user is re-checked after it returns too.
      click = bot.add_await!(Discordrb::Events::ButtonEvent, custom_id: /\Apurge_group_(confirm|cancel)_#{nonce}\z/, timeout: 30) do |button_event|
        next true if button_event.user.id == event.user.id

        button_event.respond(content: 'Only the person who ran this command can confirm it.', ephemeral: true)
        false
      end

      unless click && click.user.id == event.user.id
        next event.edit_response(content: 'Purge cancelled — no response within 30 seconds.')
      end

      click.defer_update

      next event.edit_response(content: 'Purge cancelled.') if click.custom_id == cancel_id

      # Leader status may have been revoked while the prompt was open.
      unless User.find_by(discord_id: click.user.id)&.leader
        next event.edit_response(content: 'You are no longer able to delete message groups.')
      end

      event.edit_response(content: "Deleting #{plural.call(count)} from <##{channel.id}>…")
      event.edit_response(content: purge.call)
    end


    bot.application_command(:login) do |event|
      user = User.find_by(discord_id: event.user.id)
      next event.respond(content: 'You are not able to do that!', ephemeral: true) unless user&.leader
      handle_login_code(user)
      event.respond content: 'Your login code has been sent', ephemeral: true
    end

    # The same switch as the two buttons, for people who would rather type it
    # — or who cannot find the pinned message. Anyone may use it; the reply is
    # ephemeral. Default is snipable, so a first use opts out.
    bot.application_command(:'toggle-sniping') do |event|
      result = Snipes::Preference.toggle(
        discord_id: event.user.id, username: event.user.username, display_name: safe_display_name(event)
      )
      event.respond(content: Snipes::Preference.reply_for(result.opt_out), ephemeral: true)
    rescue StandardError => e
      warn "toggle-sniping failed for #{event.user&.id}: #{e.class}: #{e.message}"
      event.respond(content: 'Something went wrong saving that — try again in a moment.', ephemeral: true)
    end

    # The /debug command used to open `binding.irb` on the host for anyone with
    # the `leader` flag — which is granted automatically from the Leaders and
    # Coordinator Discord roles. That is a remote Ruby shell handed out by role
    # assignment, so it's gone. Use `bin/console` locally instead.
  end

  def set_modal_handlers
    bot.modal_submit custom_id: /create_event_modal_1_(\d+)/ do |event|
      id = event.custom_id.match(/create_event_modal_1_(\d+)/)[1].to_i
      handle_event_create_pt_one event, id
    end

    bot.modal_submit custom_id: /create_event_modal_2_(\d+)/ do |event|
      id = event.custom_id.match(/create_event_modal_2_(\d+)/)[1].to_i
      handle_event_create_pt_two event, id
    end

    bot.modal_submit custom_id: /create_event_modal_3_(\d+)/ do |event|
      id = event.custom_id.match(/create_event_modal_3_(\d+)/)[1].to_i
      handle_event_create_pt_three event, id
    end
  end

  def set_button_handlers
    bot.button custom_id: /event_create_modal_1_(\d+)/ do |event|
      next event.respond(content: 'You don\'t have permission to do this!') unless User.find_by(discord_id: event.user.id)&.leader
      id = event.custom_id.match(/event_create_modal_1_(\d+)/)[1].to_i
      event_create_pt_one event, id
    end

    bot.button custom_id: /event_create_modal_2_(\d+)/ do |event|
      next event.respond(content: 'You don\'t have permission to do this!') unless User.find_by(discord_id: event.user.id)&.leader
      id = event.custom_id.match(/event_create_modal_2_(\d+)/)[1].to_i
      event_create_pt_two event, id
    end

    bot.button custom_id: /event_create_modal_3_(\d+)/ do |event|
      next event.respond(content: 'You don\'t have permission to do this!') unless User.find_by(discord_id: event.user.id)&.leader
      id = event.custom_id.match(/event_create_modal_3_(\d+)/)[1].to_i
      event_create_pt_three event, id
    end

    bot.button custom_id: /event_disable_(\d+)/ do |event|
      next event.respond(content: 'You don\'t have permission to do this!') unless User.find_by(discord_id: event.user.id)&.leader
      event.defer_update
      id = event.custom_id.match(/event_disable_(\d+)/)[1].to_i
      event_disable event, id
    end

    # A driver confirming they have their roster. Deliberately not leader-gated
    # — the person pressing it is the driver, and the only thing they can do is
    # confirm their own message.
    bot.button custom_id: /dispatch_ack_(\d+)/ do |event|
      acknowledge_dispatch event, event.custom_id.match(/dispatch_ack_(\d+)/)[1].to_i
    end

    # "Don't snipe me" / "Changed my mind". Anyone may press; the reply is
    # ephemeral so the shared message never changes for other people.
    bot.button custom_id: /\A(snipes_optout|snipes_optin)\z/ do |event|
      set_snipes_preference event, opt_out: event.custom_id == Snipes::Notice::OPT_OUT_ID
    end

    bot.button custom_id: /event_delete_(\d+)/ do |event|
      next event.respond(content: 'You don\'t have permission to do this!') unless User.find_by(discord_id: event.user.id)&.leader
      event.defer_update
      id = event.custom_id.match(/event_delete_(\d+)/)[1].to_i
      event_delete event, id
    end
  end

  def set_event_handlers
    @bot.member_join do |event|
      handle_member_join event
    end

    @bot.member_leave do |event|
      handle_member_leave event
    end

    # No :message filter — discordrb fixes handler attributes at registration
    # time, and the set of messages we watch changes while the bot runs. The
    # filtering is one indexed lookup in SignupOption.for_reaction.
    @bot.reaction_add do |event|
      handle_reaction_add event
    end

    @bot.reaction_remove do |event|
      handle_reaction_remove event
    end

    @bot.reaction_remove_all do |event|
      handle_reaction_remove_all event
    end

    # Every message, everywhere the bot can see; the enforcer's first check is
    # "is this the snipes channel", so this is one indexed lookup per message.
    @bot.message do |event|
      handle_message event
    end
  end

  def handle_message(event)
    Snipes::Enforcer.new(@bot).call(event.message)
  rescue StandardError => e
    warn "snipes enforcer failed: #{e.class}: #{e.message}"
  end

  def set_snipes_preference(event, opt_out:)
    result = Snipes::Preference.set(
      discord_id: event.user.id, opt_out: opt_out,
      username: event.user.username, display_name: safe_display_name(event)
    )
    event.respond(content: Snipes::Preference.reply_for(result.opt_out), ephemeral: true)
  rescue StandardError => e
    warn "snipes preference failed for #{event.user&.id}: #{e.class}: #{e.message}"
    event.respond(content: 'Something went wrong saving that — try again in a moment.', ephemeral: true)
  end

  # Every handler swallows its exceptions. discordrb logs and carries on, but a
  # typo in a service would otherwise be invisible until someone noticed the
  # board was wrong.
  def handle_reaction_add(event)
    Signup::ReactionSink.new.add(
      message_id: event.message_id,
      emoji_key: Signup::EmojiKey.from_reaction_event(event),
      discord_user_id: event.user_id,
      username: event.user&.username,
      display_name: safe_display_name(event),
      bot: event.user&.bot_account?
    )
  rescue StandardError => e
    warn "reaction_add failed: #{e.class}: #{e.message}"
  end

  def handle_reaction_remove(event)
    # Uses event.user_id (patched in), not event.user — on a remove there is no
    # member payload, so #user can cost an HTTP round trip for an id we already
    # have and only need to look up locally.
    Signup::ReactionSink.new.remove(
      message_id: event.message_id,
      emoji_key: Signup::EmojiKey.from_reaction_event(event),
      discord_user_id: event.user_id
    )
  rescue StandardError => e
    warn "reaction_remove failed: #{e.class}: #{e.message}"
  end

  def handle_reaction_remove_all(event)
    Signup::ReactionSink.new.remove_all(message_id: event.message_id)
  rescue StandardError => e
    warn "reaction_remove_all failed: #{e.class}: #{e.message}"
  end

  def safe_display_name(event)
    event.user&.display_name
  rescue StandardError
    nil
  end

  # Mark the DM confirmed, and tell the driver it landed. The button is left in
  # place but disabled, so the DM still reads as a confirmed one when they scroll
  # back to it rather than looking like it was never pressed.
  #
  # @param event [Discordrb::Events::ButtonEvent]
  # @param id [Integer] dispatch_messages.id
  def acknowledge_dispatch(event, id)
    message = DispatchMessage.find_by(id: id)
    return event.respond(content: 'That ride has been cancelled.', ephemeral: true) if message.nil?

    # A second press is not an error: Discord will happily deliver one if the
    # driver taps twice, and they should see the same confirmation either way.
    message.acknowledge!

    event.update_message(content: event.message.content) do |_, view|
      view.row do |row|
        row.button(label: 'Confirmed', style: :secondary, disabled: true,
                   custom_id: "dispatch_ack_#{id}", emoji: { name: '✅' })
      end
    end
  rescue StandardError => e
    warn "dispatch ack #{id} failed: #{e.class}: #{e.message}"
  end

  # @param event [Discordrb::Events::ButtonEvent]
  # @param id [Integer]
  # @return event creation part one modal [Discordrb::Webhooks::Modal]
  def event_create_pt_one(event, id)
    evt = Event.find id
    loc = evt.location

    event.show_modal(title: 'Part 1', custom_id: "create_event_modal_1_#{'%05d' % id}") do |modal|
      modal.row do |row|
        row.text_input(style: :short, custom_id: 'name', label: 'Name', placeholder: evt.name, required: false)
      end
      modal.row do |row|
        row.text_input(style: :short, custom_id: 'location', label: 'Location', placeholder: (loc&.name), required: false)
      end
      modal.row do |row|
        row.text_input(style: :short, custom_id: 'lat', label: 'Latitude', placeholder: loc&.lat&.to_s, required: false)
      end
      modal.row do |row|
        row.text_input(style: :short, custom_id: 'lon', label: 'Longitude', placeholder: loc&.lon&.to_s, required: false)
      end
      modal.row do |row|
        row.text_input(style: :short, custom_id: 'channel', label: 'Channel Name', placeholder: evt.channel&.name, required: false)
      end
    end
  end

  # @param event [Discordrb::Events::ModalSubmitEvent]
  # @param id [Integer]
  # @return updated message interaction [Discordrb::Events::InteractionCreateEvent]
  def handle_event_create_pt_one(event, id)
    evt = Event.find(id)

    loc = if event.value('location') #God, please forgive me for this block
      Location.search_by_name(event.value('location')).first
    elsif event.value('lat') && event.value('lon')
      Location.search_by_coords(event.value('lat'), event.value('lon')).first
    end || @map.create_new_location(event.value('location') || { lat: event.value('lat'), lon: event.value('lon') }) || evt.location

    values = {
      name: event.value('name') || evt.name,
      location: loc,
      channel: Channel.for_rides.find_by(name: event.value('channel')) || evt.channel
    }.delete_if{ |_, value| value.nil? || (value.is_a?(String) && value.empty?) }

    evt.update(values)

    _, pt_2_button, pt_3_button, disable_button = get_changable_event_create_components event, id

    emoji, style = if !(evt.name && evt.location && evt.channel)
      [ nil, :primary ]
    else
      [ TanukiEmoji.find_by_alpha_code(':ballot_box_with_check:').codepoints, :success ]
    end

    event.update_message content: event.message.content do |_, view|
      view.row do |row|
        row.button label: 'Pt 1', style: style, custom_id: "event_create_modal_1_#{'%05d' % id}", emoji: emoji&.to_s
        row.button label: 'Pt 2', style: pt_2_button.style, custom_id: "event_create_modal_2_#{'%05d' % id}", emoji: pt_2_button.emoji&.to_s
        row.button label: 'Pt 3', style: pt_3_button.style, custom_id: "event_create_modal_3_#{'%05d' % id}", emoji: pt_3_button.emoji&.to_s
        row.button label: disable_button.label, style: disable_button.style, custom_id: "event_disable_#{'%05d' % id}", emoji: disable_button.emoji&.to_s
        row.button label: 'Delete event', style: :danger, custom_id: "event_delete_#{'%05d' % id}"
      end
    end
  end

  # @param event [Discordrb::Events::ButtonEvent]
  # @param id [Integer]
  # @return event creation part two modal [Discordrb::Webhooks::Modal]
  def event_create_pt_two(event, id)
    evt = Event.find(id)
    event.show_modal(title: 'Part 2', custom_id: "create_event_modal_2_#{'%05d' % evt.id}") do |modal|
      modal.row do |row|
        row.text_input(style: :short, custom_id: 'start_time', label: 'Start Time', placeholder: evt.start_time, required: false)
      end
      modal.row do |row|
        row.text_input(style: :short, custom_id: 'end_time', label: 'End Time', placeholder: evt.end_time, required: false)
      end
      modal.row do |row|
        row.text_input(style: :short, custom_id: 'repeat', label: 'Repeat every (week/never(blank))', placeholder: evt.repeats_every, required: false)
      end
    end
  end

  # @param event [Discordrb::Events::ModalSubmitEvent]
  # @param id [Integer]
  # @return updated message interaction [Discordrb::Events::InteractionCreateEvent]
  def handle_event_create_pt_two(event, id)
    evt = Event.find(id)

    values = {
      start_time: Chronic.parse(event.value('start_time')) || evt.start_time,
      end_time: Chronic.parse(event.value('end_time')) || evt.end_time,
      repeats_every: event.value('repeat').nil? || (event.value('repeat').empty? ? 'never' : event.value('repeat').downcase) || evt.repeats_every
    }.delete_if{ |_, value| value.nil? || (value.is_a?(String) && value.empty?) }

    evt.update(values)

    pt_1_button, _, pt_3_button, disable_button = get_changable_event_create_components event, id

    emoji, style = if !(evt.start_time && evt.end_time)
      [ nil, :primary ]
    else
      [ TanukiEmoji.find_by_alpha_code(':ballot_box_with_check:').codepoints, :success ]
    end


    event.update_message content: event.message.content do |_, view|
      view.row do |row|
        row.button label: 'Pt 1', style: pt_1_button.style, custom_id: "event_create_modal_1_#{'%05d' % id}", emoji: pt_1_button.emoji&.to_s
        row.button label: 'Pt 2', style: style, custom_id: "event_create_modal_2_#{'%05d' % id}", emoji: emoji&.to_s
        row.button label: 'Pt 3', style: pt_3_button.style, custom_id: "event_create_modal_3_#{'%05d' % id}", emoji: pt_3_button.emoji&.to_s
        row.button label: disable_button.label, style: disable_button.style, custom_id: "event_disable_#{'%05d' % id}", emoji: disable_button.emoji&.to_s
        row.button label: 'Delete event', style: :danger, custom_id: "event_delete_#{'%05d' % id}"
      end
    end
  end

  # @param event [Discordrb::Events::ButtonEvent]
  # @param id [Integer]
  # @return event creation part two modal [Discordrb::Webhooks::Modal]
  def event_create_pt_three(event, id)
    evt = Event.find(id)
    event.show_modal(title: 'Part 3', custom_id: "create_event_modal_3_#{'%05d' % evt.id}") do |modal|
      modal.row do |row|
        row.text_input(style: :paragraph, custom_id: 'message', label: 'Message', placeholder: evt.message, required: false)
      end
      modal.row do |row|
        row.text_input(style: :short, custom_id: 'reaction_1', label: 'Reaction 1 (name/character/blank)', placeholder: evt.emojis&.first&.modal_display, required: false)
      end
      modal.row do |row|
        row.text_input(style: :short, custom_id: 'reaction_2', label: 'Reaction 2 (name/character/blank)', placeholder: evt.emojis&.second&.modal_display, required: false)
      end
      modal.row do |row|
        row.text_input(style: :short, custom_id: 'reaction_3', label: 'Reaction 3 (name/character/blank)', placeholder: evt.emojis&.third&.modal_display, required: false)
      end
      modal.row do |row|
        row.text_input(style: :short, custom_id: 'reaction_4', label: 'Reaction 4 (name/character/blank)', placeholder: evt.emojis&.fourth&.modal_display, required: false)
      end
    end
  end

  # @param event [Discordrb::Events::ModalSubmitEvent]
  # @param id [Integer]
  # @return updated message interaction [Discordrb::Events::InteractionCreateEvent]
  def handle_event_create_pt_three(event, id)
    evt = Event.find(id)

    emojis = 1.upto(4).map do |x| #using i is for your normal cs major
      response = event.value("reaction_#{x}")
      if t_emoji = TanukiEmoji.find_by_codepoints(response)
        Emoji.find_or_create_by(name: t_emoji.name)
      elsif t_emoji = TanukiEmoji.find_by_alpha_code(":#{response.remove(':')}:")
        Emoji.find_or_create_by(name: t_emoji.name)
      elsif emoji = Emoji.find_by(name: response)
        emoji
      elsif emoji = Emoji.find_by(discord_id: response.to_i)
        emoji
      else
        nil
      end
    end.delete_if{ |value| value.nil? } || evt.emojis

    values = {
      message: event.value('message') || evt.message,
      emojis: emojis
    }.delete_if{ |_, value| value.nil? || (value.is_a?(String) && value.empty?) || (value.is_a?(Array) && value.empty?) }

    evt.update(values)

    pt_1_button, pt_2_button, _, disable_button = get_changable_event_create_components event, id

    emoji, style = if !(evt.message && evt.emojis.length > 0)
      [ nil, :primary ]
    else
      [ TanukiEmoji.find_by_alpha_code(':ballot_box_with_check:').codepoints, :success ]
    end

    # Nothing to schedule: the sign-up publisher polls every 30 seconds and
    # picks this occurrence up on its own. The call that used to be here
    # (`bot_schedule(evt)`) raised NoMethodError on a nil scheduler every time.

    event.update_message content: event.message.content do |_, view|
      view.row do |row|
        row.button label: 'Pt 1', style: pt_1_button.style, custom_id: "event_create_modal_1_#{'%05d' % id}", emoji: pt_1_button.emoji&.to_s
        row.button label: 'Pt 2', style: pt_2_button.style, custom_id: "event_create_modal_2_#{'%05d' % id}", emoji: pt_2_button.emoji&.to_s
        row.button label: 'Pt 3', style: style, custom_id: "event_create_modal_3_#{'%05d' % id}", emoji: emoji&.to_s
        row.button label: disable_button.label, style: disable_button.style, custom_id: "event_disable_#{'%05d' % id}", emoji: disable_button.emoji&.to_s
        row.button label: 'Delete event', style: :danger, custom_id: "event_delete_#{'%05d' % id}"
      end
    end
  end

  # @param event [Discordrb::Events::SubcommandBuilder]
  # @param id [Integer]
  # @return event creation part one modal [Discordrb::Webhooks::Modal]
  def event_create_message(event)
    evt = Event.create
    event.respond content: "Please fill out the following modals to create the event. All previously entered information will be shown in the text placeholders" do |_, view|
      view.row do |row|
        row.button label: 'Pt 1', style: :primary, custom_id: "event_create_modal_1_#{'%05d' % evt.id}"
        row.button label: 'Pt 2', style: :primary, custom_id: "event_create_modal_2_#{'%05d' % evt.id}"
        row.button label: 'Pt 3', style: :primary, custom_id: "event_create_modal_3_#{'%05d' % evt.id}"
        row.button label: 'Disable event', style: :danger, custom_id: "event_disable_#{'%05d' % evt.id}"
        row.button label: 'Delete event', style: :danger, custom_id: "event_delete_#{'%05d' % evt.id}"
      end
    end
  end

  # @param event [Discordrb::Events::ButtonEvent]
  # @param id [Integer]
  # @return edit message to say event is disabled [Discordrb::Events::InteractionCreateEvent]
  def event_disable(event, id)
    evt = Event.find(id)
    evt.update(disabled: !evt.disabled)

    pt_1_button, pt_2_button, pt_3_button, disable_button = get_changable_event_create_components event, id

    emoji, style, label = if disable_button.emoji
      [ nil, :danger, 'Disable event' ]
    else
      [ TanukiEmoji.find_by_alpha_code(':pause_button:').codepoints, :secondary, 'Enable event' ]
    end


    event.edit_response content: event.message.content do |_, view|
      view.row do |row|
        row.button label: 'Pt 1', style: pt_1_button.style, custom_id: "event_create_modal_1_#{'%05d' % id}", emoji: pt_1_button.emoji&.to_s
        row.button label: 'Pt 2', style: pt_2_button.style, custom_id: "event_create_modal_2_#{'%05d' % id}", emoji: pt_2_button.emoji&.to_s
        row.button label: 'Pt 3', style: pt_3_button.style, custom_id: "event_create_modal_3_#{'%05d' % id}", emoji: pt_3_button.emoji&.to_s
        row.button label: label, style: style, custom_id: "event_disable_#{'%05d' % id}", emoji: emoji&.to_s
        row.button label: 'Delete event', style: :danger, custom_id: "event_delete_#{'%05d' % id}"
      end
    end
  end

  # @param event [Discordrb::Events::ButtonEvent]
  # @param id [Integer]
  # @return delete message for event [Discordrb::Events::InteractionCreateEvent]
  def event_delete(event, id)
    evt = Event.find(id)

    # A past occurrence is the only record of who rode with whom, and
    # `has_many :rides, dependent: :destroy` would take the roster with it. Only
    # an occurrence nobody ever signed up for is safe to actually delete.
    if evt.rides.any?
      evt.update(disabled: true)
    else
      evt.destroy
    end

    event.delete_response
  end

  # @param event [Discordrb::Events::ModalSubmitEvent]
  # @param id [Integer]
  # @return part 1, part 2, part3, and disable buttons [Array<Discordrb::Components::Button>]
  def get_changable_event_create_components(event, id)
    [
      event.get_component("event_create_modal_1_#{'%05d' % id}"),
      event.get_component("event_create_modal_2_#{'%05d' % id}"),
      event.get_component("event_create_modal_3_#{'%05d' % id}"),
      event.get_component("event_disable_#{'%05d' % id}")
    ]
  end

  # @param user [User]
  def handle_login_code(user)
    code = passgen
    user.update(password: code, password_confirmation: code)
    @bot.user(user.discord_id).dm("Here is your login code: #{code}")
  end

  # @param event [Discordrb::Events::ServerMemberAddEvent]
  def handle_member_join(event)
    return unless Server.find_by(name: ABIDE_SERVER_NAME)&.discord_id == event.server.id #we only care if it's the abide server
    User.find_or_create_by(discord_id: event.member.id) do |user|
      pass = passgen
      user.username = event.member.username
      user.name = event.member.display_name
      user.leader = event.member.permission?(:administrator) || event.member.role?('Leaders') || event.member.role?('Coordinator')
      user.password = pass
      user.password_confirmation = pass
    end
  end

  # Deliberately does not delete anything.
  #
  # This used to be `User.find_by(discord_id: …).destroy`, and with
  # `User has_many :rides, dependent: :destroy` that took every historical ride
  # with it — so every graduating senior wiped themselves out of every past
  # roster each May, along with their clash pairs. It also raised NoMethodError
  # on nil for anyone the bot had never recorded.
  #
  # Keeping the row costs one stale name in a picker; deleting it costs the
  # history the whole dashboard is built on.
  #
  # @param event [Discordrb::Events::ServerMemberDeleteEvent]
  def handle_member_leave(event)
    return unless Server.find_by(name: ABIDE_SERVER_NAME)&.discord_id == event.server.id

    user = User.find_by(discord_id: event.member.id)
    return if user.nil?

    warn "#{user.display_name} left the server; keeping their record and ride history"
  rescue StandardError => e
    warn "member_leave handler failed: #{e.class}: #{e.message}"
  end
end

# i[' ]?a?m (.+)
