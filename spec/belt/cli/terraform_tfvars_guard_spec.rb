# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'belt/cli/terraform_command'

# A git worktree has no gitignored terraform.tfvars, only the example. Deploying
# from one ran Terraform on the variable defaults and planned to destroy the
# environment's DNS zone, certificate and custom domain.
RSpec.describe Belt::CLI::TerraformCommand, '.require_tfvars!' do
  around do |example|
    Dir.mktmpdir do |dir|
      @env_dir = dir
      example.run
    end
  end

  def touch(name)
    File.write(File.join(@env_dir, name), '')
  end

  it 'aborts when the example is there and terraform.tfvars is not' do
    touch('terraform.tfvars.example')

    expect { described_class.require_tfvars!(@env_dir, env: {}) }
      .to raise_error(SystemExit).and output(/terraform\.tfvars is missing/).to_stderr
  end

  it 'passes when the variables come from TF_VAR_* (CI with no tfvars file)' do
    touch('terraform.tfvars.example')

    expect { described_class.require_tfvars!(@env_dir, env: { 'TF_VAR_domain' => 'example.com' }) }
      .not_to raise_error
  end

  it 'passes when terraform.tfvars is there' do
    touch('terraform.tfvars.example')
    touch('terraform.tfvars')

    expect { described_class.require_tfvars!(@env_dir) }.not_to raise_error
  end

  it 'passes when the environment has no example (tfvars may be optional)' do
    expect { described_class.require_tfvars!(@env_dir) }.not_to raise_error
  end
end
