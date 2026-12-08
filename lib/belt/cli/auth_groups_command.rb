# frozen_string_literal: true

require 'json'
require 'open3'
require 'optparse'
require_relative 'environment_config'
require_relative 'nested_environment'
require_relative 'terraform_command'

module Belt
  module CLI
    # `belt auth grant|revoke|list` — who is in which Cognito group of an
    # environment's user pool. Terraform makes the groups (`belt g auth --groups`);
    # membership is managed here, so an apply can never hand out access.
    #
    #   belt auth grant  sam@example.com fulfillment -e dev
    #   belt auth revoke sam@example.com admins -e dev
    #   belt auth list -e dev
    #
    # A person can be in several groups: grant only adds the groups named, revoke
    # only removes the groups named.
    class AuthGroupsCommand
      ACTIONS = %w[grant revoke list].freeze
      GROUP_NAME = /\A[A-Za-z0-9][A-Za-z0-9_-]*\z/
      TOKEN_NOTE = "  Someone already signed in keeps their token's old groups until it refreshes " \
                   '(within the hour) or they sign in again.'

      def self.run(args)
        new(args).run
      end

      def initialize(args)
        @options = {}
        parse_options(args)
        @action = args.shift
        @args = args
      end

      def run
        usage_error("Unknown auth command: #{@action || '(none)'}") unless ACTIONS.include?(@action)

        @env = @options[:env] || ENV.fetch('BELT_ENV', nil)
        usage_error('No environment given. Pass -e ENV or set BELT_ENV.') if @env.nil? || @env.empty?

        apply_env_config!
        @pool_id = resolve_pool_id
        send(@action)
      end

      private

      # --- actions

      def grant
        username, groups = user_and_groups
        groups.each do |group|
          aws!('admin-add-user-to-group', '--username', username, '--group-name', group)
        end
        puts "✅ #{username} added to #{groups.join(', ')} in #{@env}"
        print_groups_of(username)
      end

      def revoke
        username, groups = user_and_groups
        groups.each do |group|
          aws!('admin-remove-user-from-group', '--username', username, '--group-name', group)
        end
        puts "✅ #{username} removed from #{groups.join(', ')} in #{@env}"
        print_groups_of(username)
        groups.each do |group|
          puts "⚠️  Nobody is in #{group} in #{@env} now." if members_of(group, limit: 1).empty?
        end
      end

      def list
        groups_by_user = Hash.new { |hash, username| hash[username] = [] }
        pool_groups.each do |group|
          members_of(group).each { |username| groups_by_user[username] << group }
        end

        users = (aws!('list-users')['Users'] || []).map do |user|
          { email: email_of(user), status: user['UserStatus'].to_s, groups: groups_by_user[user['Username']] }
        end
        return puts("No users in #{@env} (#{@pool_id}).") if users.empty?

        print_user_table(users.sort_by { |user| user[:email].downcase })
      end

      def print_user_table(users)
        width = users.map { |user| user[:email].length }.max
        status_width = users.map { |user| user[:status].length }.max
        puts "Users in #{@env} (#{@pool_id}):"
        users.each do |user|
          groups = user[:groups].empty? ? '(no groups)' : user[:groups].join(', ')
          puts "  #{user[:email].ljust(width)}  #{user[:status].ljust(status_width)}  #{groups}"
        end
      end

      def print_groups_of(username)
        held = (aws!('admin-list-groups-for-user', '--username', username)['Groups'] || []).map { |g| g['GroupName'] }
        puts "  Groups now: #{held.empty? ? '(none)' : held.join(', ')}"
        puts TOKEN_NOTE
      end

      # --- arguments

      def user_and_groups
        who = @args.shift
        groups = @args.dup
        usage_error("belt auth #{@action} needs a user and at least one group") if who.nil? || groups.empty?

        bad = groups.grep_v(GROUP_NAME)
        abort "✗ Invalid group name: #{bad.join(', ')}" if bad.any?

        unknown = groups - pool_groups
        if unknown.any?
          have = pool_groups.empty? ? '(none)' : pool_groups.join(', ')
          abort "✗ No group #{unknown.join(', ')} in #{@env} (#{@pool_id}). It has: #{have}\n  " \
                'Create groups with `belt g auth --groups a,b`, then deploy.'
        end

        [resolve_username(who), groups]
      end

      # An email is looked up, since a pool's usernames are not always emails (with
      # public signup they are UUIDs). Anything else is taken as the username.
      def resolve_username(who)
        return who unless who.include?('@')

        abort "✗ #{who.inspect} isn't an email address" if who.match?(/["\\\s]/)

        users = aws!('list-users', '--filter', %(email = "#{who}"))['Users'] || []
        abort "✗ No user with the email #{who} in #{@env} (#{@pool_id})" if users.empty?
        if users.size > 1
          names = users.map { |user| user['Username'] }.join(', ')
          abort "✗ #{users.size} users have the email #{who}: #{names}\n  Pass the username instead."
        end

        users.first['Username']
      end

      def parse_options(args)
        OptionParser.new do |opts|
          opts.on('-e', '--env ENV') { |env| @options[:env] = env }
          opts.on('--pool NAME') { |name| @options[:pool] = name }
          opts.on('--pool-id ID') { |id| @options[:pool_id] = id }
          opts.on('--profile PROFILE') { |profile| @options[:profile] = profile }
          opts.on('-h', '--help') do
            puts usage
            exit 0
          end
        end.parse!(args)
      rescue OptionParser::ParseError => e
        usage_error(e.message)
      end

      # --- the pool

      def infra_dir
        @infra_dir ||= TerraformCommand.find_infrastructure_dir || 'infrastructure'
      end

      def apply_env_config!
        EnvironmentConfig.load(@env, infra_dir: infra_dir).apply!
      end

      def resolve_pool_id
        return @options[:pool_id] if @options[:pool_id]

        output = "cognito_user_pool_id#{pool_suffix}"
        pool_dirs.each do |dir|
          value = terraform_output(dir, output)
          return value if value
        end

        abort "✗ Could not read the terraform output #{output} for #{@env}.\n  " \
              "Deploy it first (`belt deploy #{@env}`), run `belt init #{@env}` if this checkout " \
              'has not been initialised, or pass --pool-id.'
      end

      # `belt g auth web mobile` names its outputs cognito_user_pool_id-web, -mobile.
      def pool_suffix
        name = @options[:pool].to_s.downcase.gsub(/[^a-z0-9_]/, '_')
        name.empty? || name == 'main' ? '' : "-#{name}"
      end

      # A nested environment shares its parent's pool, so the parent is asked first.
      def pool_dirs
        nested = NestedEnvironment.for(@env, infra_dir: infra_dir)
        [nested&.parent_dir, File.join(infra_dir, @env)].compact.uniq.select { |dir| Dir.exist?(dir) }
      end

      def terraform_output(dir, name)
        output, status = Open3.capture2('terraform', 'output', '-raw', name, chdir: dir, err: File::NULL)
        return nil unless status.success?

        value = output.strip
        value.empty? || value == 'null' ? nil : value
      rescue Errno::ENOENT
        nil
      end

      # --- cognito

      def pool_groups
        @pool_groups ||= (aws!('list-groups')['Groups'] || []).map { |group| group['GroupName'] }
      end

      def members_of(group, limit: nil)
        args = ['list-users-in-group', '--group-name', group]
        args += ['--limit', limit.to_s, '--no-paginate'] if limit
        (aws!(*args)['Users'] || []).map { |user| user['Username'] }
      end

      def email_of(user)
        attribute = (user['Attributes'] || []).find { |entry| entry['Name'] == 'email' }
        (attribute && attribute['Value']) || user['Username'].to_s
      end

      # Runs `aws cognito-idp <args>` against the pool and returns its JSON ({} when
      # the call prints nothing). A failure stops the command with aws's own message.
      def aws!(*args)
        cmd = ['aws', 'cognito-idp', *args, '--user-pool-id', @pool_id, '--output', 'json']
        region = @pool_id[/\A([a-z0-9-]+)_/, 1]
        cmd += ['--region', region] if region
        cmd += ['--profile', @options[:profile]] if @options[:profile]

        out, err, status = Open3.capture3(*cmd)
        abort "✗ aws cognito-idp #{args.first} failed: #{err.strip}" unless status.success?

        out.strip.empty? ? {} : JSON.parse(out)
      rescue Errno::ENOENT
        abort '✗ The aws CLI is not installed (see `belt doctor`).'
      rescue JSON::ParserError
        {}
      end

      def usage_error(message)
        puts "✗ #{message}\n\n#{usage}"
        exit 1
      end

      def usage
        <<~USAGE
          Usage: belt auth <grant|revoke|list> [arguments] -e ENV

          Who is in which Cognito group of an environment's user pool.

            belt auth grant  <email|username> <group> [group...]   Add them to the groups
            belt auth revoke <email|username> <group> [group...]   Remove them from the groups
            belt auth list                                         Every user and their groups

          A person can be in several groups. grant only adds the groups named and
          revoke only removes the groups named. Someone already signed in keeps their
          token's old groups until it refreshes (within the hour) or they sign in again.

          Options:
            -e, --env ENV        Environment (or set BELT_ENV). Required.
            --pool NAME          Which pool, when `belt g auth` made several (web, mobile)
            --pool-id ID         Use this pool id instead of reading terraform output
            --profile PROFILE    AWS profile (default: the environment's belt.rb)
            -h, --help           Show this help

          Examples:
            belt auth grant sam@example.com fulfillment -e dev
            belt auth grant sam@example.com admins fulfillment -e prod
            belt auth revoke sam@example.com admins -e prod
            belt auth list -e dev
            belt auth list -e dev --pool mobile
        USAGE
      end
    end
  end
end
