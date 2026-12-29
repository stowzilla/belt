# frozen_string_literal: true

require_relative 'env_resolver'
require_relative 'environment_config'

module Belt
  module CLI
    class TerraformCommand
      ACTIONS = %w[init plan apply destroy output].freeze

      def self.run(action, args)
        env = EnvResolver.resolve(args)

        if env.nil?
          puts "Usage: belt #{action} [environment] <name> [terraform flags...]"
          puts "\nYou can also set BELT_ENV to skip the environment argument."
          puts "\nExamples:"
          puts "  belt #{action} wups"
          puts "  belt #{action} environment dev"
          puts "  belt #{action} dev01"
          puts "  BELT_ENV=wups belt #{action}"
          puts '  belt plan staging -target=module.lambda'
          puts "\nAvailable environments:"
          list_environments.each { |e| puts "  #{e}" }
          exit 1
        end

        new(action, env, args).run
      end

      def self.list_environments
        infra_dir = find_infrastructure_dir
        return [] unless infra_dir

        Dir.children(infra_dir)
           .select { |d| File.directory?(File.join(infra_dir, d)) }
           .reject { |d| d.start_with?('.') || d == 'modules' }
           .sort
      end

      def self.find_infrastructure_dir
        %w[infrastructure infra].each do |dir|
          return dir if Dir.exist?(dir)
        end
        nil
      end

      # Refuse to run when the environment has a terraform.tfvars.example but no
      # terraform.tfvars. tfvars files are gitignored, so a fresh clone or git
      # worktree has only the example: Terraform then falls back to the variable
      # defaults (an empty domain, say) and plans to destroy whatever those
      # variables switched on, such as the DNS zone, certificate and custom domains.
      # Any TF_VAR_* in the environment skips the check: CI that passes its
      # variables that way (GitHub Actions vars) has no tfvars file on purpose.
      def self.require_tfvars!(env_dir, env: ENV)
        example = File.join(env_dir, 'terraform.tfvars.example')
        tfvars = File.join(env_dir, 'terraform.tfvars')
        return if !File.exist?(example) || File.exist?(tfvars)
        return if env.keys.any? { |key| key.start_with?('TF_VAR_') }

        abort "Error: #{tfvars} is missing (#{example} is there).\n\n" \
              "tfvars files are gitignored, so a new clone or git worktree doesn't have it.\n" \
              "Without it Terraform uses the variable defaults and can plan to destroy\n" \
              "resources those variables turn on (DNS, certificates, custom domains).\n\n" \
              "Copy it from your main checkout, or from the example and fill it in:\n  " \
              "cp <main checkout>/#{tfvars} #{tfvars}\n\n" \
              '(Setting the variables as TF_VAR_* environment variables, as CI does, skips this check.)'
      end

      def initialize(action, env, extra_args)
        @action = action
        @env = env
        @extra_args = extra_args
        @infra_dir = self.class.find_infrastructure_dir
      end

      def run
        validate!
        env_dir = File.join(@infra_dir, @env)
        self.class.require_tfvars!(env_dir) if %w[plan apply destroy].include?(@action)
        apply_env_config!
        build_zip_artifacts! if %w[plan apply].include?(@action)
        args = ['terraform', @action, *@extra_args]
        puts "belt → #{args.join(' ')}  (in #{env_dir}/)"
        Dir.chdir(env_dir) { exec(*args) }
      end

      private

      def apply_env_config!
        env_config = EnvironmentConfig.load(@env, infra_dir: @infra_dir)
        env_config.apply!
        puts "  🔑 Using AWS profile: #{env_config.aws_profile}" if env_config.aws_profile?
      end

      def build_zip_artifacts!
        require_relative 'zip_artifact_builder'
        ZipArtifactBuilder.build!(
          project_root: File.expand_path('..', @infra_dir),
          infra_dir: @infra_dir
        )
      end

      def validate!
        unless @infra_dir
          abort "Error: No infrastructure/ directory found. Run `belt generate environment #{@env}` first."
        end

        env_dir = File.join(@infra_dir, @env)
        return if Dir.exist?(env_dir)

        abort "Error: Environment '#{@env}' not found at #{env_dir}/.\n\n" \
              "Available environments:\n#{self.class.list_environments.map { |e| "  #{e}" }.join("\n")}\n\n" \
              "Create it with: belt generate environment #{@env}"
      end
    end
  end
end
