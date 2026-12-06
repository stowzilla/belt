# frozen_string_literal: true

require 'spec_helper'
require 'belt/cli/deploy_command'

RSpec.describe Belt::CLI::DeployCommand, 'after_deploy hooks' do
  subject(:cmd) { described_class.new('prod', auto_approve: true, skip_backup: true) }

  let(:hooks) { ['echo one', 'echo two'] }
  let(:env_config) do
    instance_double(Belt::CLI::EnvironmentConfig, after_deploy_hooks: hooks, after_deploy_hooks?: hooks.any?)
  end

  before do
    allow(Belt::CLI::TerraformCommand).to receive(:find_infrastructure_dir).and_return('infrastructure')
    cmd.instance_variable_set(:@env_config, env_config)
    cmd.instance_variable_set(:@project_root, '/proj')
    allow(cmd).to receive(:puts)
  end

  describe '#run_after_deploy_hooks' do
    it 'runs each hook via the shell in the project root with BELT_ENV' do
      expect(cmd).to receive(:system).with({ 'BELT_ENV' => 'prod' }, 'echo one', chdir: '/proj')
                                     .ordered.and_return(true)
      expect(cmd).to receive(:system).with({ 'BELT_ENV' => 'prod' }, 'echo two', chdir: '/proj')
                                     .ordered.and_return(true)
      cmd.send(:run_after_deploy_hooks)
    end

    it 'warns on failure and continues to the next hook' do
      allow(cmd).to receive(:system).and_return(false, true)
      cmd.send(:run_after_deploy_hooks)
      expect(cmd).to have_received(:system).twice
      expect(cmd).to have_received(:puts).with('  ⚠ after_deploy hook failed: echo one')
    end

    it 'treats a missing command (nil from system) as a failure' do
      allow(cmd).to receive(:system).and_return(nil, true)
      expect { cmd.send(:run_after_deploy_hooks) }.not_to raise_error
      expect(cmd).to have_received(:puts).with('  ⚠ after_deploy hook failed: echo one')
    end

    context 'with no hooks configured' do
      let(:hooks) { [] }

      it 'prints and runs nothing' do
        expect(cmd).not_to receive(:system)
        cmd.send(:run_after_deploy_hooks)
      end
    end
  end

  describe '#run' do
    let(:migrations_ok) { true }
    let(:confirmed) { true }

    before do
      %i[validate! load_and_apply_env_config! run_preflight_checks! ensure_lockfile_consistent!
         warn_active_path_gems! generate_routes_if_needed build_zip_artifacts! run_init run_plan
         run_apply run_apex_dns_sync sync_acm_validation_if_apex run_nested_env_hooks
         deploy_frontend_if_exists].each { |m| allow(cmd).to receive(m) }
      allow(cmd).to receive_messages(confirm_apply?: confirmed, run_migrations: migrations_ok, print_outputs: nil)
      allow(Dir).to receive(:chdir).and_yield
      allow(cmd).to receive(:system).and_return(true)
    end

    it 'runs hooks after migrations and the frontend deploy' do
      order = []
      allow(cmd).to receive(:run_migrations) { (order << :migrations) && true }
      allow(cmd).to receive(:deploy_frontend_if_exists) { order << :frontend }
      allow(cmd).to receive(:run_after_deploy_hooks) { order << :hooks }
      cmd.run
      expect(order).to eq(%i[migrations frontend hooks])
    end

    context 'when the apply is not confirmed' do
      let(:confirmed) { false }

      it 'skips hooks' do
        cmd.run
        expect(cmd).not_to have_received(:system)
      end
    end

    context 'when migrations fail' do
      let(:migrations_ok) { false }

      it 'skips hooks, notes it, and exits 1' do
        expect { cmd.run }.to raise_error(SystemExit) { |e| expect(e.status).to eq(1) }
        expect(cmd).not_to have_received(:system)
        expect(cmd).to have_received(:puts).with('  ⚠ Skipped after_deploy hooks because migrations failed.')
      end
    end

    context 'when a hook fails' do
      it 'does not change the exit status' do
        allow(cmd).to receive(:system).and_return(false)
        expect { cmd.run }.not_to raise_error
      end
    end
  end

  describe '#run_rebuild' do
    let(:migrations_ok) { true }

    before do
      %i[validate! load_and_apply_env_config! validate_aws! ensure_lockfile_consistent!
         generate_routes build_and_deploy].each { |m| allow(cmd).to receive(m) }
      allow(cmd).to receive_messages(find_lambda_dir: '/proj/lambda', find_lambda_function_name: 'fn',
                                     run_migrations: migrations_ok)
      allow(cmd).to receive(:system).and_return(true)
    end

    it 'runs hooks after a successful rebuild' do
      cmd.run_rebuild
      expect(cmd).to have_received(:system).with({ 'BELT_ENV' => 'prod' }, 'echo one', chdir: '/proj')
      expect(cmd).to have_received(:system).with({ 'BELT_ENV' => 'prod' }, 'echo two', chdir: '/proj')
    end

    context 'when migrations fail' do
      let(:migrations_ok) { false }

      it 'skips hooks and exits 1' do
        expect { cmd.run_rebuild }.to raise_error(SystemExit)
        expect(cmd).not_to have_received(:system)
      end
    end
  end
end
