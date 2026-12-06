# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'
require_relative 'env_resolver'
require_relative 'terraform_command'
require_relative 'backup_config'
require_relative 'backup_runner'
require_relative 'environment_config'
require_relative 'path_gem_materializer'
require_relative 'zip_artifact_builder'
require_relative 'nested_environment'
require_relative 'cognito_sharer'
require_relative 'dynamo_copier'
require_relative 'dns_command'
require_relative 'apex_dns_sync'
require_relative 'db_migrate_command'

module Belt
  module CLI
    class DeployCommand
      DEFAULT_DOCKER_BUILD_IMAGE = 'public.ecr.aws/sam/build-ruby3.4:latest-x86_64'
      BELT_EXE = File.expand_path('../../../exe/belt', __dir__)
      def self.run(args)
        # Handle `belt deploy frontend <env>` as before
        if args.first == 'frontend'
          args.shift
          Belt::CLI::FrontendDeployCommand.run(args)
          return
        end

        auto_approve = false
        force_confirm = false
        rebuild = false
        skip_backup = false
        backup_only = false
        skip_migrations = false
        filtered_args = []

        args.each do |arg|
          case arg
          when '--auto', '--yes', '-y'
            auto_approve = true
          when '--confirm', '--no-auto'
            force_confirm = true
          when '--rebuild'
            rebuild = true
          when '--skip-backup', '--no-backup'
            skip_backup = true
          when '--backup-only'
            backup_only = true
          when '--skip-migrations'
            skip_migrations = true
          when '-h', '--help'
            puts help_text
            exit 0
          else
            filtered_args << arg
          end
        end

        env = EnvResolver.resolve(filtered_args)

        # Default to the first available environment when none specified
        if env.nil?
          available = TerraformCommand.list_environments
          if available.any?
            env = available.first
          else
            puts 'Usage: belt deploy [environment] [options]'
            puts "\nDefaults to BELT_ENV or the first available environment."
            puts "\nOptions:"
            puts '  --auto, --yes, -y    Skip confirmation prompt (prod only; non-prod auto-approves)'
            puts '  --confirm, --no-auto Force the confirmation prompt even for non-prod envs'
            puts '  --rebuild            Rebuild and push Lambda code directly (bypasses Terraform)'
            puts '  -h, --help           Show this help'
            puts "\nExamples:"
            puts '  belt deploy                # Deploy dev (or BELT_ENV), no prompt'
            puts '  belt deploy prod           # Deploy to prod (prompts)'
            puts '  belt deploy prod --auto    # Deploy prod without confirmation'
            puts '  belt deploy --rebuild      # Fast code push (no infra changes)'
            puts '  belt deploy frontend dev              # Deploy frontend(s)'
            puts '  belt deploy frontend dev --frontend ops'
            puts "\nNo environments found. Run `belt generate environment dev` first."
            exit 1
          end
        end

        # Non-prod environments auto-approve by default — prod always prompts
        # unless --auto is explicit. Pass --confirm to force the prompt anywhere.
        auto_approve = true if !force_confirm && !%w[prod production].include?(env)

        options = { auto_approve: auto_approve, skip_migrations: skip_migrations, extra_args: filtered_args }
        if backup_only
          new(env, **options, skip_backup: false).run_backup_only
        elsif rebuild
          new(env, **options, skip_backup: skip_backup).run_rebuild
        else
          new(env, **options, skip_backup: skip_backup).run
        end
      end

      def self.help_text
        <<~HELP
          Deploy your Belt application to AWS.

          Usage: belt deploy [environment] [options]
                 belt deploy frontend <environment>

          This runs the full deployment lifecycle:
            1. Ensure Gemfile.lock is consistent (fix stale PATH refs)
            2. Regenerate route manifests
            3. Run pre-deploy backups (if configured in belt.rb)
            4. Build sidecar Lambda zips Terraform needs at plan time
            5. terraform init    (initialize providers/modules)
            6. terraform plan    (preview changes)
            7. Prompt for confirmation (prod only; non-prod auto-approves)
            8. terraform apply   (deploy changes)
            9. Nested envs: share parent Cognito + copy DynamoDB if empty
           10. Run pending data migrations in db/migrate (see `belt db:migrate`)

          Options:
            --auto, --yes, -y    Skip confirmation prompt (auto-approve). Non-prod
                                 environments auto-approve by default, so this is only
                                 needed for prod.
            --confirm, --no-auto Force the confirmation prompt even for non-prod envs
            --rebuild            Rebuild and push Lambda code directly (bypasses Terraform).
                                 Much faster for code-only changes — packages gems via Docker,
                                 zips, and pushes with `aws lambda update-function-code`.
            --skip-backup        Skip pre-deploy backup phase
            --no-backup          Alias for --skip-backup
            --backup-only        Run backups only, do not deploy
            --skip-migrations    Don't run pending db/migrate data migrations
            -h, --help           Show this help

          Environment:
            Defaults to BELT_ENV if set, otherwise the first available environment.

          Backup Configuration:
            Create `infrastructure/<env>/belt.rb` to configure backups:

              Belt.configure do |config|
                config.backups do
                  dynamodb :all
                  cognito :users, :pool_config
                  s3 :legal_documents
                  retention snapshots: 90, cognito: 10, s3: 10
                end
              end

          Examples:
            belt deploy                # Deploy dev (or BELT_ENV), no prompt
            belt deploy prod           # Deploy to prod (prompts for confirmation)
            belt deploy prod --auto    # Deploy to prod without confirmation (CI mode)
            belt deploy dev --confirm  # Force the confirmation prompt on dev
            belt deploy --rebuild      # Fast code push to dev (no infra changes)
            belt deploy prod --rebuild # Fast code push to prod
            belt deploy prod --skip-backup  # Skip backups for this deploy
            belt deploy prod --backup-only  # Run backups without deploying
            belt deploy frontend dev              # Deploy frontend asset(s)
            belt deploy frontend dev --frontend ops
        HELP
      end

      def initialize(env, auto_approve: false, skip_backup: false, skip_migrations: false, extra_args: [])
        @env = env
        @auto_approve = auto_approve
        @skip_backup = skip_backup
        @skip_migrations = skip_migrations
        @extra_args = extra_args
        @infra_dir = TerraformCommand.find_infrastructure_dir
        @project_root = find_project_root
      end

      def run
        validate!
        load_and_apply_env_config!
        run_preflight_checks!
        env_dir = File.join(@infra_dir, @env)

        puts "belt → deploying #{@env} (in #{env_dir}/)\n\n"

        ensure_lockfile_consistent!
        warn_active_path_gems!
        generate_routes_if_needed
        run_backups unless @skip_backup
        build_zip_artifacts!

        Dir.chdir(env_dir) do
          run_init
          run_plan
          return unless confirm_apply?

          run_apply
        end

        # Sync apex DNS records to root zone (if this is a prod/apex environment)
        run_apex_dns_sync

        # Sync ACM validation CNAMEs for apex domains (e.g., prod)
        # This handles the case where prod uses the apex domain (example.com)
        # and needs validation CNAMEs in the root zone, not the env's zone.
        sync_acm_validation_if_apex

        puts "\n✅ Deployed #{@env} successfully!"
        print_outputs(env_dir)

        run_nested_env_hooks

        migrations_ok = run_migrations

        deploy_frontend_if_exists

        run_after_deploy_hooks if migrations_ok
        puts '  ⚠ Skipped after_deploy hooks because migrations failed.' if !migrations_ok && hooks_configured?

        puts "\n   Run `belt server` to view your app locally (auto-connects to the deployed API)."
        exit 1 unless migrations_ok
      end

      def run_backup_only
        validate!
        load_and_apply_env_config!

        puts "belt → running backups for #{@env}\n\n"

        backup_config = load_backup_config
        if backup_config.nil?
          puts "No backup configuration found for #{@env}."
          puts "Create infrastructure/#{@env}/belt.rb to configure backups."
          puts "\nExample:"
          puts '  Belt.configure do |config|'
          puts '    config.backups do'
          puts '      dynamodb :all'
          puts '    end'
          puts '  end'
          exit 1
        end

        run_backup_phase(backup_config)
        puts "\n✅ Backups complete for #{@env}!"
      end

      def run_rebuild
        validate!
        load_and_apply_env_config!
        validate_aws!

        puts "belt → rebuilding Lambda for #{@env}\n\n"

        lambda_dir = find_lambda_dir
        abort 'Error: Cannot find lambda/ directory.' unless lambda_dir

        function_name = find_lambda_function_name
        abort 'Error: Cannot determine Lambda function name from Terraform state.' unless function_name

        ensure_lockfile_consistent!
        generate_routes(lambda_dir)
        build_and_deploy(lambda_dir, function_name)
        migrations_ok = run_migrations
        run_after_deploy_hooks if migrations_ok
        puts '  ⚠ Skipped after_deploy hooks because migrations failed.' if !migrations_ok && hooks_configured?
        exit 1 unless migrations_ok
      end

      private

      def load_and_apply_env_config!
        @env_config = EnvironmentConfig.load(@env, infra_dir: @infra_dir)
        @env_config.apply!
        print_env_config_info
      end

      def hooks_configured?
        @env_config&.after_deploy_hooks?
      end

      # Runs the commands declared with `config.after_deploy` in
      # infrastructure/<env>/belt.rb. The deploy has already succeeded, so a
      # failing hook only warns; it never changes the exit status.
      def run_after_deploy_hooks
        return unless hooks_configured?

        puts "\n━━━ after_deploy hooks ━━━"
        @env_config.after_deploy_hooks.each do |hook|
          puts "  → #{hook}"
          ok = system({ 'BELT_ENV' => @env }, hook, chdir: @project_root)
          puts "  ⚠ after_deploy hook failed: #{hook}" unless ok
        end
      end

      def print_env_config_info
        puts "  🔑 Using AWS profile: #{@env_config.aws_profile}" if @env_config.aws_profile?
        return unless @env_config.env_vars?

        @env_config.env_vars.each_key do |key|
          puts "  📌 Setting #{key}"
        end
      end

      def find_project_root
        # Walk up from infra dir to find project root (where Gemfile lives)
        dir = @infra_dir ? File.dirname(@infra_dir) : Dir.pwd
        while dir != '/'
          return dir if File.exist?(File.join(dir, 'Gemfile'))

          dir = File.dirname(dir)
        end
        Dir.pwd
      end

      def find_lambda_dir
        candidates = [
          File.join(@project_root, 'lambda'),
          File.join(Dir.pwd, 'lambda')
        ]
        candidates.find { |d| Dir.exist?(d) }
      end

      def validate!
        unless @infra_dir
          abort "Error: No infrastructure/ directory found.\n" \
                "Run `belt generate environment #{@env}` first."
        end

        env_dir = File.join(@infra_dir, @env)
        return if Dir.exist?(env_dir)

        abort "Error: Environment '#{@env}' not found at #{env_dir}/.\n\n" \
              "Available environments:\n#{TerraformCommand.list_environments.map { |e| "  #{e}" }.join("\n")}\n\n" \
              "Create it with: belt generate environment #{@env}"
      end

      def run_preflight_checks!
        require_relative 'doctor_command'
        doctor = DoctorCommand.new(preflight: true)
        return if doctor.run

        abort 'Deploy blocked. Fix the issues above, then try again.'
      end

      def validate_aws!
        stdout, status = Open3.capture2('aws', 'sts', 'get-caller-identity', '--output', 'json')
        unless status.success?
          abort "Error: AWS credentials not available.\n" \
                'Run `aws sso login` or configure AWS_PROFILE.'
        end
        @aws_account = begin
          JSON.parse(stdout)['Account']
        rescue StandardError
          nil
        end
      end

      # ─── ACM Validation Sync ────────────────────────────────────────

      # For apex environments (prod), ACM validation CNAMEs need to be in the
      # root zone (managed by infrastructure/dns), not the environment's zone.
      # This is because the registrar points to the root zone, which is
      # authoritative for the apex domain.
      def sync_acm_validation_if_apex
        # Only sync if DNS infrastructure exists
        return unless Dir.exist?(File.join(@infra_dir, '..', 'infrastructure', 'dns')) ||
                      Dir.exist?('infrastructure/dns')

        # Check if this is an apex environment
        return unless apex_environment?

        DnsCommand.sync_acm_validation_if_needed(@env)
      end

      def apex_environment?
        %w[prod production].include?(@env)
      end

      # ─── Backup Phase ───────────────────────────────────────────────

      def run_backups
        backup_config = load_backup_config
        return unless backup_config

        run_backup_phase(backup_config)
        puts ''
      end

      def load_backup_config
        @env_config.backups? ? @env_config.backup_config : nil
      end

      def run_backup_phase(backup_config)
        puts '━━━ pre-deploy backup ━━━'
        app_name = detect_app_name_for_backup
        runner = BackupRunner.new(@env, backup_config, infra_dir: @infra_dir, app_name: app_name)
        runner.run
      end

      def detect_app_name_for_backup
        # Try terraform.tfvars first for the app name
        tfvars_file = File.join(@infra_dir, @env, 'terraform.tfvars')
        if File.exist?(tfvars_file)
          match = File.read(tfvars_file).match(/^\s*app_name\s*=\s*"([^"]+)"/)
          return match[1] if match

          match = File.read(tfvars_file).match(/^\s*project\s*=\s*"([^"]+)"/)
          return match[1] if match
        end

        # Try variables.tf for a default app_name value
        vars_file = File.join(@infra_dir, @env, 'variables.tf')
        if File.exist?(vars_file)
          content = File.read(vars_file)
          if content.match?(/variable\s+"app_name"/)
            block_match = content.match(/variable\s+"app_name"\s*\{([^}]*)\}/m)
            if block_match
              default_match = block_match[1].match(/default\s*=\s*"([^"]+)"/)
              return default_match[1] if default_match
            end
          end
        end

        # Fall back to directory name
        File.basename(@project_root)
      end

      # Ensure Gemfile.lock doesn't have stale PATH references that will break
      # the Docker-based gem build. If the Gemfile no longer uses `path:` but the
      # lockfile still references a PATH source, refresh the lock.
      def ensure_lockfile_consistent!
        gemfile = File.join(@project_root, 'Gemfile')
        lockfile = File.join(@project_root, 'Gemfile.lock')
        return unless File.exist?(gemfile) && File.exist?(lockfile)

        gemfile_content = File.read(gemfile)
        lockfile_content = File.read(lockfile)

        # Find gems that are PATH-sourced in the lockfile but NOT path-sourced in the Gemfile
        stale_path_gems = detect_stale_path_gems(gemfile_content, lockfile_content)
        return if stale_path_gems.empty?

        puts '  🔧 Fixing stale Gemfile.lock ' \
             "(#{stale_path_gems.join(', ')} referenced as PATH but Gemfile uses RubyGems)"
        Dir.chdir(@project_root) do
          success = system('bundle', 'lock', '--update', *stale_path_gems)
          unless success
            puts "  ⚠ `bundle lock --update #{stale_path_gems.join(' ')}` failed — trying full bundle update"
            system('bundle', 'update', *stale_path_gems)
          end
        end
        puts ''
      end

      def detect_stale_path_gems(gemfile_content, lockfile_content)
        stale = []

        # Parse PATH sections from lockfile
        # Format:
        #   PATH
        #     remote: ../something
        #     specs:
        #       gem_name (version)
        lockfile_content.scan(/^PATH\n\s+remote:.*?\n\s+specs:\n((?:\s{4}\S.*\n?)+)/m).each do |match|
          match[0].scan(/^\s{4}(\S+)\s/).each do |gem_match|
            gem_name = gem_match[0]
            # Check if the Gemfile still uses path: for this gem
            # Match patterns like: gem 'name', path: ... or gem "name", path: ...
            has_path_in_gemfile = gemfile_content.match?(/gem\s+['"]#{Regexp.escape(gem_name)}['"].*path:/)
            stale << gem_name unless has_path_in_gemfile
          end
        end

        stale
      end

      def find_lambda_function_name
        env_dir = File.join(@infra_dir, @env)
        return nil unless Dir.exist?(File.join(env_dir, '.terraform'))

        # Get function name from terraform state
        Dir.chdir(env_dir) do
          output, status = Open3.capture2('terraform', 'output', '-json')
          return nil unless status.success?

          data = begin
            JSON.parse(output)
          rescue StandardError
            {}
          end

          # Try lambda_functions output first
          if data['lambda_functions']
            funcs = data['lambda_functions']['value']
            if funcs.is_a?(Hash) && funcs.any?
              return funcs.values.first # ARN — we need just the function name
            end
          end

          # Fallback: parse from terraform state directly
          state_output, state_status = Open3.capture2('terraform', 'state', 'show', 'conveyor_belt.main')
          return nil unless state_status.success?

          # Look for lambda function names in state
          state_output.match(/function_name\s*=\s*"([^"]+)"/)&.captures&.first
        end
      end

      def generate_routes_if_needed
        lambda_dir = find_lambda_dir
        return unless lambda_dir

        generate_routes(lambda_dir)
      end

      def generate_routes(lambda_dir)
        routes_dir = File.join(lambda_dir, 'lib', 'routes')
        FileUtils.mkdir_p(routes_dir)

        puts '  🗺️  Regenerating route manifests...'
        success = system('belt', 'routes', '--namespace', 'all', '--output-dir', routes_dir)
        if success
          puts '  ✅ Routes updated'
        else
          puts '  ⚠ Route generation failed — using existing manifests'
        end
        puts ''
      end

      def build_and_deploy(lambda_dir, function_identifier)
        # Extract function name from ARN if needed
        function_name = if function_identifier.include?(':')
                          function_identifier.split(':').last
                        else
                          function_identifier
                        end

        build_dir = Dir.mktmpdir('belt-rebuild-')

        begin
          puts '  📦 Building Lambda package...'
          assemble_package(lambda_dir, build_dir)
          build_gems(build_dir, function_name)
          zip_file = create_zip(build_dir)

          puts '  🚀 Deploying to AWS...'
          deploy_to_lambda(function_name, zip_file)

          puts "\n✅ Lambda #{function_name} rebuilt and deployed!"
          puts ''
          puts '  📋 View logs:'
          puts "    aws logs tail /aws/lambda/#{function_name} --follow"
        ensure
          FileUtils.rm_rf(build_dir)
        end
      end

      def assemble_package(lambda_dir, build_dir)
        # Copy handler file(s) — .rb files at root of lambda/
        Dir.glob(File.join(lambda_dir, '*.rb')).each do |f|
          FileUtils.cp(f, build_dir)
        end

        # Copy shared directories
        %w[controllers models lib helpers templates serializers jobs config].each do |dir|
          src = File.join(lambda_dir, dir)
          FileUtils.cp_r(src, File.join(build_dir, dir)) if Dir.exist?(src)
        end

        # Copy Gemfile from project root
        gemfile = File.join(@project_root, 'Gemfile')
        lockfile = File.join(@project_root, 'Gemfile.lock')
        FileUtils.cp(gemfile, build_dir) if File.exist?(gemfile)
        FileUtils.cp(lockfile, build_dir) if File.exist?(lockfile)

        copy_vendor_cache(build_dir)
        materialize_path_gems!(build_dir)

        puts '    📁 Copied handlers, controllers, models, lib, config'
      end

      # Stage prebuilt .gem files so Docker `bundle install` can install unreleased
      # gems as normal package installs (with specifications/), not path/git layouts.
      # Prefer project-root vendor/cache (next to Gemfile — Bundler's natural path);
      # fall back to lambda/vendor/cache for older layouts.
      def copy_vendor_cache(build_dir)
        cache_dir = [
          File.join(@project_root, 'vendor', 'cache'),
          File.join(@project_root, 'lambda', 'vendor', 'cache')
        ].find { |dir| Dir.exist?(dir) && !Dir.empty?(dir) }
        return unless cache_dir

        dest = File.join(build_dir, 'vendor', 'cache')
        FileUtils.mkdir_p(dest)
        FileUtils.cp_r(Dir.glob(File.join(cache_dir, '*')), dest)
        gem_count = Dir.glob(File.join(dest, '*.gem')).size
        puts "    📦 Copied vendor/cache (#{gem_count} local gem(s))"
      end

      # path: gems install under bundler/gems/ with no specifications/ — Lambda's
      # bare `require 'belt'` can't see them. Build real .gem files into the
      # package's vendor/cache and pin versions in the *build* Gemfile/lock only.
      def materialize_path_gems!(build_dir)
        gems = PathGemMaterializer.materialize!(build_dir, project_root: @project_root)
        return if gems.empty?

        puts "    🔧 Materialized path gem(s) → vendor/cache: #{gems.join(', ')}"
      end

      # path: gems need host-side materialize before Docker install. --rebuild
      # always does it. Full terraform apply needs a conveyor-belt build that
      # includes path-gem materialize (discord-vendor-cache-gemfile-parent+).
      def warn_active_path_gems!
        lockfile = File.join(@project_root, 'Gemfile.lock')
        return unless File.exist?(lockfile)
        return unless File.read(lockfile).match?(/^PATH\n/)

        puts '  ⚠ Gemfile.lock has PATH gems (path: in Gemfile).'
        puts "    Safe now: belt deploy #{@env} --rebuild (always materializes)."
        puts '    Full terraform apply needs conveyor-belt with path-gem materialize.'
        puts '    Or pin a version + drop a built .gem in vendor/cache/'
        puts ''
      end

      def build_gems(build_dir, function_name)
        puts '    🐳 Building gems in Docker (Lambda-compatible)...'

        uid = Process.uid
        gid = Process.gid

        image = detect_docker_build_image(function_name)

        docker_cmd = [
          'docker', 'run', '--rm',
          '--platform', 'linux/amd64',
          '-v', "#{build_dir}:/var/task",
          '-w', '/var/task',
          image,
          '/bin/bash', '-c',
          "bundle config set --local path 'vendor/bundle' && " \
          "bundle config set --local without 'development test' && " \
          'bundle config set silence_root_warning 1 && ' \
          'bundle install --jobs 4 && ' \
          'bundle clean --force && ' \
          "chown -R #{uid}:#{gid} vendor/"
        ]

        output, status = Open3.capture2e(*docker_cmd)
        unless status.success?
          puts output
          abort "\n✗ Gem build failed. Check Docker is running and the Gemfile is valid."
        end

        # Strip fat from vendor bundle
        strip_vendor_fat(build_dir)
        puts '    ✅ Gems installed'
      end

      # Picks the image gems are compiled in. Native extensions and the
      # vendor/bundle/ruby/<abi> path must match the function's runtime, so:
      #   1. docker_build_image on the conveyor_belt resource (fully custom)
      #   2. the live function's runtime (ruby4.0 → build-ruby4.0)
      #   3. ruby_version in the env's conveyor-belt provider block
      #   4. DEFAULT_DOCKER_BUILD_IMAGE
      def detect_docker_build_image(function_name)
        env_dir = File.join(@infra_dir, @env)

        image = docker_build_image_from_state(env_dir)
        if image
          puts "    📦 Using custom build image: #{image}"
          return image
        end

        version = ruby_version_from_lambda(function_name) || ruby_version_from_provider(env_dir)
        return DEFAULT_DOCKER_BUILD_IMAGE unless version

        image = "public.ecr.aws/sam/build-ruby#{version}:latest-x86_64"
        puts "    📦 Using build image for Ruby #{version}: #{image}"
        image
      end

      def docker_build_image_from_state(env_dir)
        return nil unless Dir.exist?(File.join(env_dir, '.terraform'))

        Dir.chdir(env_dir) do
          output, status = Open3.capture2('terraform', 'state', 'show', 'conveyor_belt.main')
          return nil unless status.success?

          output[/docker_build_image\s*=\s*"([^"]+)"/, 1]
        end
      end

      # "ruby4.0" → "4.0"
      def ruby_version_from_lambda(function_name)
        output, status = Open3.capture2(
          'aws', 'lambda', 'get-function-configuration',
          '--function-name', function_name,
          '--query', 'Runtime',
          '--output', 'text'
        )
        return nil unless status.success?

        output.strip[/\Aruby(\d+\.\d+)\z/, 1]
      end

      def ruby_version_from_provider(env_dir)
        main_tf = File.join(env_dir, 'main.tf')
        return nil unless File.exist?(main_tf)

        File.read(main_tf)[/^\s*ruby_version\s*=\s*"([^"]+)"/, 1]
      end

      def strip_vendor_fat(build_dir)
        vendor_dir = File.join(build_dir, 'vendor')
        return unless Dir.exist?(vendor_dir)

        # Remove docs, tests, and non-runtime files from gems
        Dir.glob(File.join(vendor_dir, 'bundle/ruby/*/gems/*/')).each do |gem_dir|
          %w[spec test tests doc docs examples benchmarks].each do |fat_dir|
            FileUtils.rm_rf(File.join(gem_dir, fat_dir))
          end
        end

        # Remove non-essential files
        exts = %w[*.md *.rdoc *.txt *.c *.h *.o Makefile *.log CHANGELOG* HISTORY* LICENSE* README* .gitignore
                  .travis.yml .rubocop.yml Rakefile]
        exts.each do |pattern|
          Dir.glob(File.join(vendor_dir, '**', pattern)).each do |f|
            FileUtils.rm_f(f) if File.file?(f)
          end
        end

        # Strip debug symbols from native extensions
        Dir.glob(File.join(vendor_dir, '**/*.so')).each do |so_file|
          system('strip', '--strip-debug', so_file, err: File::NULL, out: File::NULL)
        end
      end

      def create_zip(build_dir)
        zip_file = File.join(Dir.tmpdir, "belt-lambda-#{@env}-#{Time.now.to_i}.zip")

        Dir.chdir(build_dir) do
          output, status = Open3.capture2e('zip', '-qr', zip_file, '.')
          unless status.success?
            puts output
            abort "\n✗ Failed to create ZIP"
          end
        end

        size_mb = (File.size(zip_file) / 1024.0 / 1024.0).round(1)
        puts "    🗜️  Package: #{size_mb}MB"
        zip_file
      end

      def deploy_to_lambda(function_name, zip_file)
        _output, status = Open3.capture2(
          'aws', 'lambda', 'update-function-code',
          '--function-name', function_name,
          '--zip-file', "fileb://#{zip_file}",
          '--output', 'json'
        )

        FileUtils.rm_f(zip_file)

        unless status.success?
          abort "\n✗ Failed to update Lambda function code.\n  " \
                "Function: #{function_name}\n  " \
                'Check that the function exists and you have permissions.'
        end

        # Wait for update to complete
        print '    Waiting for Lambda to be ready...'
        30.times do
          sleep 1
          state_output, = Open3.capture2(
            'aws', 'lambda', 'get-function',
            '--function-name', function_name,
            '--query', 'Configuration.LastUpdateStatus',
            '--output', 'text'
          )
          case state_output.strip
          when 'Successful'
            puts ' ✅'
            return
          when 'Failed'
            puts ' ✗'
            abort '    Lambda update failed. Check CloudWatch logs.'
          end
          print '.'
        end
        puts ' (timed out waiting, but code was pushed)'
      end

      def build_zip_artifacts!
        ZipArtifactBuilder.build!(project_root: @project_root, infra_dir: @infra_dir)
      end

      def run_init
        puts '━━━ terraform init ━━━'
        # -input=false: never block on an interactive prompt. In an automated
        # deploy there is nobody at the keyboard, so a prompt would hang forever.
        success = system('terraform', 'init', '-input=false')
        abort "\n✗ terraform init failed" unless success
        puts ''
      end

      def run_plan
        puts '━━━ terraform plan ━━━'

        stderr_buffer = run_terraform_plan
        return if stderr_buffer.nil? # Success

        # If ACM for_each error, auto-bootstrap and retry
        return if acm_for_each_error?(stderr_buffer) && acm_bootstrap_succeeded?

        abort "\n✗ terraform plan failed"
      end

      # Returns nil on success, stderr buffer on failure
      def run_terraform_plan
        require 'open3'
        stderr_buffer = +''

        # -input=false makes terraform fail fast on any missing input instead of
        # prompting. TF_IN_AUTOMATION trims interactive hints from the output.
        # We also close stdin immediately below so that even if terraform tried
        # to read from it, it gets EOF rather than blocking forever — this is
        # what caused `belt deploy` to hang indefinitely on an unanswered prompt.
        tf_env = { 'TF_IN_AUTOMATION' => '1' }
        tf_cmd = ['terraform', 'plan', '-input=false', '-out=tfplan', *@extra_args]

        Open3.popen3(tf_env, *tf_cmd) do |stdin, stdout, stderr, wait_thr|
          stdin.close

          stdout_thread = Thread.new do
            while (line = stdout.gets)
              print line
            end
          end

          stderr_thread = Thread.new do
            while (line = stderr.gets)
              stderr_buffer << line
              $stderr.print line
            end
          end

          stdout_thread.join
          stderr_thread.join

          return nil if wait_thr.value.success?
        end

        stderr_buffer
      end

      def acm_for_each_error?(output)
        # Detect the ACM certificate for_each chicken-and-egg error
        output.include?('for_each') &&
          output.include?('domain_validation_options') &&
          output.include?('cannot be determined until apply')
      end

      # Returns true if bootstrap succeeded and retry plan passed
      def acm_bootstrap_succeeded?
        puts ''
        puts '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
        puts '  ACM CERTIFICATE BOOTSTRAP'
        puts '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
        puts ''
        puts '  First-time deploy detected. Terraform needs the ACM certificate'
        puts '  to exist before it can create DNS validation records.'
        puts ''
        puts '  Creating certificate now...'
        puts ''

        # Phase 1: Create the certificate only
        success = system('terraform', 'apply', '-input=false',
                         '-target=module.app.aws_acm_certificate.app', '-auto-approve')
        unless success
          puts ''
          puts '  ✗ Certificate creation failed.'
          return false
        end

        puts ''
        puts '  ✓ Certificate created. Re-running plan...'
        puts ''

        # Phase 2: Retry the plan
        stderr_buffer = run_terraform_plan
        if stderr_buffer.nil?
          puts ''
          return true # Success!
        end

        # Still failing - something else is wrong
        puts ''
        puts '  ✗ Plan still failing after bootstrap. Check the errors above.'
        false
      end

      def confirm_apply?
        return true if @auto_approve

        if @env == 'prod' || @env == 'production'
          print "⚠️  You are about to deploy to \e[1;31m#{@env}\e[0m. Continue? [y/N] "
        else
          print "Apply these changes to #{@env}? [y/N] "
        end

        response = $stdin.gets
        return true if response&.strip&.downcase&.start_with?('y')

        puts 'Cancelled.'
        cleanup_plan
        false
      end

      def run_apply
        puts '━━━ terraform apply ━━━'
        success = system('terraform', 'apply', '-input=false', 'tfplan')
        cleanup_plan
        abort "\n✗ terraform apply failed" unless success
      end

      def cleanup_plan
        FileUtils.rm_f('tfplan')
      end

      def run_apex_dns_sync
        sync = ApexDnsSync.new(@env, infra_dir: @infra_dir)
        return unless sync.needs_sync?

        puts ''
        sync.run
      end

      def run_nested_env_hooks
        nested = NestedEnvironment.for(@env, infra_dir: @infra_dir)
        return unless nested

        puts "\n━━━ nested environment (parent: #{nested.parent}) ━━━"
        CognitoSharer.new(nested).run

        app_name = detect_app_name_for_backup
        parent_profile = EnvironmentConfig.load(nested.parent, infra_dir: @infra_dir).aws_profile
        child_profile = EnvironmentConfig.load(nested.env, infra_dir: @infra_dir).aws_profile

        DynamoCopier.new(
          from_prefixes: prefixes_for(app_name, nested.parent),
          to_prefixes: prefixes_for(app_name, nested.env),
          from_profile: parent_profile,
          to_profile: child_profile,
          label: "#{nested.parent} → #{nested.env}"
        ).run
      end

      # Both the raw and S3/DNS-safe (underscore→dash, lowercased) forms of the
      # table-name prefix, since app names may contain underscores.
      def prefixes_for(app_name, env_name)
        raw = "#{app_name}-#{env_name}-"
        sanitized = raw.tr('_', '-').downcase
        [raw, sanitized].uniq
      end

      # Runs pending db/migrate data migrations in a child `belt db:migrate`
      # so the app's code is booted in its own process, not the deployer's.
      # Runs after the nested-env DynamoDB copy so copied rows get migrated
      # too. Returns false on failure: the infra is already live, so the rest
      # of the deploy continues and the exit status reports the failure.
      def run_migrations # rubocop:disable Naming/PredicateMethod
        return true if @skip_migrations || !DbMigrateCommand.migrations?(@project_root)

        puts "\n━━━ data migrations ━━━"
        return true if system(migration_child_env, Gem.ruby, BELT_EXE, 'db:migrate', @env, '--yes',
                              chdir: @project_root)

        puts "\n  ⚠ Data migrations failed for #{@env}. The deploy itself succeeded."
        puts "    Fix the migration and run `belt db:migrate #{@env}` to retry."
        false
      end

      # Load the app's bundle before the belt CLI does. Otherwise the CLI's own
      # `require 'json'` activates the newest installed json, and db:migrate's
      # `bundler/setup` then fails with "You have already activated json X,
      # but your Gemfile requires json Y" (Fizzy #1734).
      def migration_child_env
        gemfile = File.join(@project_root, 'Gemfile')
        return {} unless File.exist?(gemfile)

        rubyopt = ENV.fetch('RUBYOPT', '')
        rubyopt = "-rbundler/setup #{rubyopt}".strip unless rubyopt.include?('bundler/setup')
        { 'BUNDLE_GEMFILE' => gemfile, 'RUBYOPT' => rubyopt }
      end

      def deploy_frontend_if_exists
        require_relative 'frontend_registry'
        require_relative 'frontend_deploy_command'

        frontends = FrontendRegistry.new.existing
        return if frontends.empty?

        frontends.each do |frontend|
          puts "\n━━━ #{frontend.label} deploy ━━━"
          Belt::CLI::FrontendDeployCommand.new(@env, frontend: frontend).run
        rescue StandardError => e
          puts "\n  ⚠ #{frontend.label.capitalize} deploy failed: #{e.message}"
          puts "    Run `belt deploy frontend #{@env} --frontend #{frontend.name}` manually to retry."
        end
      end

      def print_outputs(env_dir)
        Dir.chdir(env_dir) do
          output = `terraform output 2>/dev/null`.strip
          return if output.empty?

          puts "\nOutputs:"
          output.each_line do |line|
            puts "  #{line}"
          end

          # Show DNS guidance if name_servers are present and this looks like a first deploy
          print_dns_guidance if output.include?('name_servers')
        end
      end

      def print_dns_guidance
        # Check if there's a marker file indicating DNS guidance was already shown
        marker = File.join(@infra_dir, @env, '.dns_configured')
        return if File.exist?(marker)

        domain = detect_domain_from_tfvars
        return unless domain

        puts ''
        puts '  ┌─────────────────────────────────────────────────────────────┐'
        puts '  │ DNS SETUP REQUIRED                                          │'
        puts '  ├─────────────────────────────────────────────────────────────┤'
        puts '  │ Point your domain to the name_servers shown above.          │'
        puts '  │                                                             │'
        puts '  │ • External registrar (GoDaddy, Namecheap, etc.):            │'
        puts '  │   Update nameservers in your registrar\'s DNS settings.      │'
        puts '  │                                                             │'
        puts '  │ • Domain in AWS Route53 Registered Domains:                 │'
        puts '  │   Route53 → Registered Domains → Name servers → Edit.       │'
        puts '  │                                                             │'
        puts "  │ Verify: dig +short NS #{domain.ljust(38)}│"
        puts '  │                                                             │'
        puts '  │ This message won\'t appear on subsequent deploys.            │'
        puts '  └─────────────────────────────────────────────────────────────┘'

        # Create the marker so we don't nag on every deploy
        File.write(marker, "DNS guidance shown at #{Time.now}\n")
      end

      def detect_domain_from_tfvars
        tfvars_file = File.join(@infra_dir, @env, 'terraform.tfvars')
        return nil unless File.exist?(tfvars_file)

        match = File.read(tfvars_file).match(/^\s*domain\s*=\s*"([^"]+)"/)
        match[1] if match
      end
    end
  end
end
