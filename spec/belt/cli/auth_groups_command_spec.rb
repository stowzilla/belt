# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'belt/cli/auth_groups_command'
require 'fileutils'
require 'tmpdir'

RSpec.describe Belt::CLI::AuthGroupsCommand do
  let(:pool_id) { 'us-east-1_TestPool' }
  let(:ok) { instance_double(Process::Status, success?: true) }
  let(:failed) { instance_double(Process::Status, success?: false) }
  # Every `aws cognito-idp` call made: [subcommand, *its arguments].
  let(:calls) { [] }
  let(:terraform_calls) { [] }
  let(:terraform_outputs) { { 'cognito_user_pool_id' => pool_id } }
  let(:pool_groups) { %w[admins fulfillment] }
  let(:users) { [user('sam@example.com')] }
  let(:members) { { 'admins' => ['sam@example.com'], 'fulfillment' => [] } }

  def user(username, email: username, status: 'CONFIRMED')
    { 'Username' => username, 'UserStatus' => status, 'Attributes' => [{ 'Name' => 'email', 'Value' => email }] }
  end

  def arg(args, flag)
    args[args.index(flag) + 1] if args.include?(flag)
  end

  def respond(sub, args)
    case sub
    when 'list-groups' then { 'Groups' => pool_groups.map { |name| { 'GroupName' => name } } }
    when 'list-users'
      wanted = arg(args, '--filter')&.[](/"(.*)"/, 1)
      { 'Users' => users.select { |u| wanted.nil? || u['Attributes'].first['Value'] == wanted } }
    when 'list-users-in-group'
      { 'Users' => members.fetch(arg(args, '--group-name')).map { |name| { 'Username' => name } } }
    when 'admin-list-groups-for-user'
      name = arg(args, '--username')
      { 'Groups' => members.select { |_group, names| names.include?(name) }.keys.map { |g| { 'GroupName' => g } } }
    when 'admin-add-user-to-group'
      members[arg(args, '--group-name')] |= [arg(args, '--username')]
      nil
    when 'admin-remove-user-from-group'
      members[arg(args, '--group-name')] -= [arg(args, '--username')]
      nil
    end
  end

  around do |example|
    Dir.mktmpdir do |tmpdir|
      FileUtils.mkdir_p(File.join(tmpdir, 'infrastructure', 'dev'))
      saved = ENV.to_h.slice('BELT_ENV', 'AWS_PROFILE')
      ENV.delete('BELT_ENV')
      Dir.chdir(tmpdir) { example.run }
    ensure
      ENV.delete('BELT_ENV')
      ENV.delete('AWS_PROFILE')
      saved.each { |key, value| ENV[key] = value }
    end
  end

  before do
    allow(Open3).to receive(:capture2) do |*cmd, **opts|
      terraform_calls << [cmd, opts[:chdir]]
      value = terraform_outputs[cmd.last]
      value ? [value, ok] : ['', failed]
    end
    allow(Open3).to receive(:capture3) do |*cmd|
      expect(cmd.first(2)).to eq(%w[aws cognito-idp])
      sub, *args = cmd.drop(2)
      calls << [sub, *args]
      json = respond(sub, args)
      [json ? JSON.generate(json) : '', '', ok]
    end
  end

  def run(*args)
    described_class.run(args)
  end

  def subcommands
    calls.map(&:first)
  end

  def quietly(&)
    expect(&).to raise_error(SystemExit).and output.to_stderr
  end

  describe 'grant' do
    it 'adds the user to the named groups only and removes nothing' do
      expect { run('grant', 'sam@example.com', 'fulfillment', '-e', 'dev') }
        .to output(/sam@example.com added to fulfillment in dev.*Groups now: admins, fulfillment.*until it refreshes/m)
        .to_stdout

      expect(members).to eq('admins' => ['sam@example.com'], 'fulfillment' => ['sam@example.com'])
      expect(subcommands).not_to include('admin-remove-user-from-group')
      expect(subcommands.count('admin-add-user-to-group')).to eq(1)
    end

    it 'targets the pool from terraform output, in its region' do
      expect { run('grant', 'sam@example.com', 'fulfillment', '-e', 'dev') }.to output.to_stdout

      expect(terraform_calls).to eq([[%w[terraform output -raw cognito_user_pool_id], 'infrastructure/dev']])
      expect(calls).to all(include('--user-pool-id', pool_id, '--region', 'us-east-1'))
    end

    it 'takes several groups' do
      members['admins'] = []
      expect { run('grant', 'sam@example.com', 'admins', 'fulfillment', '-e', 'dev') }.to output.to_stdout

      expect(members.values).to all(eq(['sam@example.com']))
    end

    it 'resolves an email to the username the pool knows them by' do
      users.replace([user('3f2a-uuid', email: 'sam@example.com')])

      expect { run('grant', 'sam@example.com', 'fulfillment', '-e', 'dev') }.to output(/3f2a-uuid added/).to_stdout

      expect(calls).to include(include('list-users', '--filter', 'email = "sam@example.com"'))
      expect(members['fulfillment']).to eq(['3f2a-uuid'])
    end

    it 'takes anything without an @ as the username, with no lookup' do
      expect { run('grant', 'sam', 'fulfillment', '-e', 'dev') }.to output(/sam added/).to_stdout

      expect(subcommands).not_to include('list-users')
    end

    it 'stops before changing anything when nobody has that email' do
      quietly { run('grant', 'nobody@example.com', 'fulfillment', '-e', 'dev') }

      expect(subcommands).not_to include('admin-add-user-to-group')
    end

    it 'stops when several users share the email' do
      users.replace([user('a', email: 'sam@example.com'), user('b', email: 'sam@example.com')])

      expect { run('grant', 'sam@example.com', 'fulfillment', '-e', 'dev') }
        .to raise_error(SystemExit).and output(/2 users have the email.*a, b/m).to_stderr
    end

    it 'refuses an email that would break out of the filter' do
      quietly { run('grant', 'a"b@example.com', 'fulfillment', '-e', 'dev') }

      expect(subcommands).not_to include('list-users')
    end

    it 'stops on a group the pool does not have, naming the ones it does' do
      expect { run('grant', 'sam@example.com', 'packers', '-e', 'dev') }
        .to raise_error(SystemExit).and output(/No group packers.*admins, fulfillment.*belt g auth --groups/m).to_stderr

      expect(subcommands).not_to include('admin-add-user-to-group')
    end

    it 'prints the aws error when a call fails' do
      allow(Open3).to receive(:capture3).and_return(['', 'AccessDeniedException: no', failed])

      expect { run('grant', 'sam', 'admins', '-e', 'dev') }
        .to raise_error(SystemExit).and output(/list-groups failed: AccessDeniedException: no/).to_stderr
    end
  end

  describe 'revoke' do
    it 'removes only the named groups' do
      members['fulfillment'] = ['sam@example.com', 'kim@example.com']

      expect { run('revoke', 'sam@example.com', 'fulfillment', '-e', 'dev') }
        .to output(/removed from fulfillment in dev.*Groups now: admins/m).to_stdout

      expect(members).to eq('admins' => ['sam@example.com'], 'fulfillment' => ['kim@example.com'])
      expect(subcommands).not_to include('admin-add-user-to-group')
    end

    it 'warns when a group is left with nobody in it' do
      expect { run('revoke', 'sam@example.com', 'admins', '-e', 'dev') }
        .to output(/Groups now: \(none\).*Nobody is in admins in dev now/m).to_stdout
    end

    it 'says nothing about an empty group while someone is still in it' do
      members['admins'] << 'kim@example.com'

      expect { run('revoke', 'sam@example.com', 'admins', '-e', 'dev') }
        .not_to output(/Nobody is in/).to_stdout
    end
  end

  describe 'list' do
    it 'prints every user by email with their status and groups' do
      users.replace([user('sam@example.com'), user('uuid-1', email: 'al@example.com', status: 'FORCE_CHANGE_PASSWORD')])
      members['fulfillment'] = ['uuid-1', 'sam@example.com']

      expect { run('list', '-e', 'dev') }.to output(<<~OUT).to_stdout
        Users in dev (us-east-1_TestPool):
          al@example.com   FORCE_CHANGE_PASSWORD  fulfillment
          sam@example.com  CONFIRMED              admins, fulfillment
      OUT
    end

    it 'shows a user in no group' do
      members['admins'] = []

      expect { run('list', '-e', 'dev') }.to output(/sam@example.com\s+CONFIRMED\s+\(no groups\)/).to_stdout
    end
  end

  describe 'which environment and pool' do
    it 'refuses to guess the environment' do
      expect { run('list') }.to raise_error(SystemExit).and output(/No environment given/).to_stdout
      expect(calls).to be_empty
    end

    it 'falls back to BELT_ENV' do
      ENV['BELT_ENV'] = 'dev'

      expect { run('list') }.to output(/Users in dev/).to_stdout
    end

    it "uses the environment's aws profile, and --profile over it" do
      File.write('infrastructure/dev/belt.rb', "Belt.configure { |config| config.aws_profile = 'devprofile' }\n")
      saved = ENV.to_h.slice('AWS_ACCESS_KEY_ID', 'AWS_SECRET_ACCESS_KEY')
      saved.each_key { |key| ENV.delete(key) }

      expect { run('list', '-e', 'dev', '--profile', 'other') }.to output.to_stdout

      expect(ENV.fetch('AWS_PROFILE', nil)).to eq('devprofile')
      expect(calls).to all(include('--profile', 'other'))
    ensure
      saved.each { |key, value| ENV[key] = value }
    end

    it 'reads a named pool from its suffixed output' do
      terraform_outputs.replace('cognito_user_pool_id-mobile' => 'eu-west-1_Mobile')

      expect { run('list', '-e', 'dev', '--pool', 'mobile') }.to output(/eu-west-1_Mobile/).to_stdout

      expect(calls).to all(include('--user-pool-id', 'eu-west-1_Mobile', '--region', 'eu-west-1'))
    end

    it 'skips terraform when given --pool-id' do
      expect { run('list', '-e', 'dev', '--pool-id', 'us-west-2_Given') }.to output(/us-west-2_Given/).to_stdout

      expect(terraform_calls).to be_empty
    end

    it "asks the parent environment for a nested environment's pool" do
      FileUtils.mkdir_p('infrastructure/fizzy1')
      File.write('infrastructure/fizzy1/terraform.tfvars', %(parent_environment = "dev"\n))

      expect { run('list', '-e', 'fizzy1') }.to output(/Users in fizzy1/).to_stdout

      expect(terraform_calls.first.last).to eq('infrastructure/dev')
    end

    it 'says to deploy or pass --pool-id when the output is missing' do
      terraform_outputs.clear

      expect { run('list', '-e', 'dev') }
        .to raise_error(SystemExit).and output(/cognito_user_pool_id.*belt deploy dev.*--pool-id/m).to_stderr
      expect(calls).to be_empty
    end
  end

  it 'prints usage for an unknown action' do
    expect { run('promote', '-e', 'dev') }
      .to raise_error(SystemExit).and output(/Unknown auth command: promote/).to_stdout
  end

  it 'is wired up as `belt auth`' do
    require 'belt/cli'
    expect(Belt::CLI::COMMANDS['auth']).to eq(described_class)
  end
end
