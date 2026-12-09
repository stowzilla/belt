# frozen_string_literal: true

require 'spec_helper'

class SpecRolesAbility < Belt::Ability
  role :admin, group: :admins do
    can :manage, :all
  end

  role :fulfillment do
    can %i[index show ship], :orders
  end

  signed_in do
    can :session, :users
  end
end

class SpecRolesController < BeltController::Base
  authorize_with SpecRolesAbility
end

# An app that reads roles from somewhere other than the token.
class SpecRolesLookupController < SpecRolesController
  class << self
    attr_accessor :lookups
  end

  def current_roles
    self.class.lookups += 1
    [:fulfillment]
  end
end

class SpecRolesUser < ActiveItem::Base
  cognito_authenticatable
end

# Had a `roles` of its own before the macro ran.
class SpecRolesOwnRolesUser < ActiveItem::Base
  attr_accessor :roles

  def ability
    :mine
  end

  cognito_authenticatable
end

# Declares its own `roles` after the macro.
class SpecRolesLateRolesUser < ActiveItem::Base
  cognito_authenticatable
  attr_accessor :roles
end

RSpec.describe Belt::Authentication::Roles do
  after { Belt.reset_configuration! }

  def event(claims)
    { 'requestContext' => { 'authorizer' => { 'claims' => claims } } }
  end

  def controller(claims, klass: SpecRolesController)
    klass.new(event: event(claims), body: {})
  end

  describe 'current_user in an app with no user model' do
    before { Belt.configuration.authentication.user_class = 'NoSuchUserModel' }

    it 'knows its roles, most access first, however API Gateway sent the groups' do
      user = controller({ 'sub' => 'abc', 'cognito:groups' => '[fulfillment, admins, other]' }).current_user

      expect(user.roles).to eq(%i[admin fulfillment])
      expect(user.role?(:admin)).to be(true)
      expect(user.role?('fulfillment')).to be(true)
      expect(user.role?(:other)).to be(false)
    end

    it 'answers can? from the ability file' do
      user = controller({ 'sub' => 'abc', 'cognito:groups' => 'fulfillment' }).current_user

      expect(user.can?(:ship, :orders)).to be(true)
      expect(user.can?(:destroy, :orders)).to be(false)
      expect(user.cannot?(:destroy, :orders)).to be(true)
      expect(user.can?(:session, :users)).to be(true)
    end

    it 'holds no roles with no groups, and still may do what anyone signed in may' do
      user = controller({ 'sub' => 'abc' }).current_user

      expect(user.roles).to eq([])
      expect(user.can?(:show, :orders)).to be(false)
      expect(user.can?(:session, :users)).to be(true)
    end

    it 'gives the same answers as the controller' do
      subject = controller({ 'sub' => 'abc', 'cognito:groups' => 'fulfillment' })

      expect(subject.current_user.roles).to eq(subject.current_roles)
      expect(subject.current_user.ability).to be(subject.current_ability)
    end

    it 'reads roles the way the app does when it overrides current_roles, and not before they are asked for' do
      SpecRolesLookupController.lookups = 0
      subject = controller({ 'sub' => 'abc' }, klass: SpecRolesLookupController)
      user = subject.current_user

      expect(SpecRolesLookupController.lookups).to eq(0)
      expect(user.roles).to eq([:fulfillment])
      expect(user.can?(:ship, :orders)).to be(true)
      expect(SpecRolesLookupController.lookups).to eq(1)
    end

    it 'holds no roles and may do nothing in an app with no ability file' do
      user = BeltController::Base.new(event: event('sub' => 'abc', 'cognito:groups' => 'admins'), body: {}).current_user

      expect(user.ability).to be_nil
      expect(user.roles).to eq([])
      expect(user.role?(:admin)).to be(false)
      expect(user.can?(:show, :orders)).to be(false)
    end
  end

  describe 'current_user in an app with a cognito_authenticatable model' do
    let(:record) { SpecRolesUser.new(id: 'abc', email: 'ada@example.com', name: 'Ada', role: 'member') }

    before do
      Belt.configuration.authentication.user_class = 'SpecRolesUser'
      allow(SpecRolesUser).to receive(:sync_from_claims!).and_return(record)
    end

    it 'is the record, and the record knows its roles' do
      user = controller({ 'sub' => 'abc', 'cognito:groups' => 'fulfillment' }).current_user

      expect(user).to be(record)
      expect(user.roles).to eq([:fulfillment])
      expect(user.role?(:fulfillment)).to be(true)
      expect(user.can?(:ship, :orders)).to be(true)
      expect(user.can?(:destroy, :orders)).to be(false)
    end

    it 'adds nothing to what the record saves or renders' do
      before_attributes = SpecRolesUser.attribute_names.dup
      user = controller({ 'sub' => 'abc', 'cognito:groups' => 'fulfillment' }).current_user
      user.roles

      expect(SpecRolesUser.attribute_names).to eq(before_attributes)
      expect(SpecRolesUser.attribute_names).not_to include('roles', 'ability', 'belt_ability_source')
      expect(user.to_h.keys).not_to include('roles', 'ability', 'belt_ability_source')
      expect(user.changed?).to be(false)
    end
  end

  describe 'a record nothing handed out as current_user' do
    it 'holds no roles and may do nothing' do
      user = SpecRolesUser.new(id: 'abc', role: 'admin')

      expect(user.ability).to be_nil
      expect(user.roles).to eq([])
      expect(user.role?(:admin)).to be(false)
      expect(user.can?(:show, :orders)).to be(false)
      expect(user.cannot?(:show, :orders)).to be(true)
    end
  end

  describe 'a model with a roles of its own' do
    it 'keeps it when it was declared before the macro' do
      user = SpecRolesOwnRolesUser.new(id: 'abc', roles: %w[owner])

      expect(user.roles).to eq(%w[owner])
      expect(user.ability).to eq(:mine)
      expect(SpecRolesOwnRolesUser.attribute_names).to include('roles')
    end

    it 'keeps it when it was declared after the macro' do
      expect(SpecRolesLateRolesUser.new(id: 'abc', roles: %w[owner]).roles).to eq(%w[owner])
    end

    it 'keeps it when a subclass of a cognito model declares it and runs the macro again' do
      subclass = Class.new(SpecRolesUser) do
        cognito_authenticatable
        attr_accessor :roles
      end

      expect(subclass.new(id: 'abc', roles: %w[owner]).roles).to eq(%w[owner])
    end
  end
end

RSpec.describe Belt::Authentication::TokenUser do
  it 'is nil for claims with no sub' do
    expect(described_class.from_claims(nil)).to be_nil
    expect(described_class.from_claims({})).to be_nil
    expect(described_class.from_claims({ 'sub' => '' })).to be_nil
  end

  it 'normalizes the email and falls back to its local part for a name, as a record does' do
    user = described_class.from_claims({ 'sub' => 'abc', 'email' => ' Ada@Example.com ' })

    expect(user).to have_attributes(email: 'ada@example.com', name: 'ada', username: nil, admin?: false,
                                    email_verified?: false)
    expect(described_class.from_claims({ 'sub' => 'abc', 'name' => 'Ada L' }).name).to eq('Ada L')
  end

  it 'is the same person as another user with the same sub' do
    ada = described_class.from_claims({ 'sub' => 'abc' })

    expect(ada).to eq(described_class.from_claims({ 'sub' => 'abc', 'email' => 'a@b.com' }))
    expect(ada).not_to eq(described_class.from_claims({ 'sub' => 'xyz' }))
  end

  it 'keeps no claims beyond the identity, in to_h, as_json or inspect' do
    user = described_class.from_claims({ 'sub' => 'abc', 'email' => 'a@b.com', 'custom:secret' => 'hush' }, admin: true)

    expect(user.to_h).to eq(id: 'abc', email: 'a@b.com', name: 'a', email_verified: false, admin: true)
    expect(user.as_json).to eq('id' => 'abc', 'email' => 'a@b.com', 'name' => 'a', 'email_verified' => false,
                               'admin' => true)
    expect(user.inspect).not_to include('hush')
    expect(user.instance_variables.map { |ivar| user.instance_variable_get(ivar) }).not_to include('hush')
  end
end
