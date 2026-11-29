# frozen_string_literal: true

require 'spec_helper'
require 'belt/cli/index_command'
require 'tmpdir'

RSpec.describe Belt::CLI::IndexCommand do
  around do |example|
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p('infrastructure/modules/app')
        FileUtils.mkdir_p('lambda/models')
        File.write('lambda/models/match.rb', "class Match < ApplicationRecord\nend\n")
        Belt::CLI::TablesCommand.new(quiet: true).run
        example.run
      end
    end
  end

  let(:tf) { File.read(described_class::DYNAMODB_TF) }

  def generate(*args)
    expect { described_class.run(['matches', 'WarningIndex', '-p', 'warn_due', *args]) }.to output.to_stdout
  end

  def warning_gsi
    tf[/global_secondary_index \{\n    name            = "WarningIndex".*?\n  \}/m]
  end

  it 'defaults to an ALL projection' do
    generate
    expect(warning_gsi).to include('projection_type = "ALL"')
  end

  it 'writes KEYS_ONLY for --projection keys_only' do
    generate('--projection', 'keys_only')
    expect(warning_gsi).to include('projection_type = "KEYS_ONLY"')
  end

  it 'writes INCLUDE and non_key_attributes for --projection include:a,b' do
    generate('--projection', 'include:warnTurn,seatId')
    expect(warning_gsi).to include('projection_type = "INCLUDE"')
    expect(warning_gsi).to include('non_key_attributes = ["warnTurn", "seatId"]')
  end

  it 'camelCases include attributes like the key options' do
    generate('--projection', 'include:warn_turn')
    expect(warning_gsi).to include('non_key_attributes = ["warnTurn"]')
  end

  it 'accepts --projection=value' do
    generate('--projection=keys_only')
    expect(warning_gsi).to include('projection_type = "KEYS_ONLY"')
  end

  it 'aborts when --projection has no value' do
    expect { described_class.run(%w[matches WarningIndex -p warn_due --projection]) }
      .to raise_error(SystemExit).and output(/--projection needs a value/).to_stderr
  end

  it 'aborts on an include projection with no attributes' do
    expect { described_class.run(%w[matches WarningIndex -p warn_due --projection include]) }
      .to raise_error(SystemExit).and output(/needs at least one attribute/).to_stderr
  end
end
