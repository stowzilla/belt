# frozen_string_literal: true

require 'spec_helper'

class SpecAbility < Belt::Ability
  role :admin, group: :admins do
    can :manage, :all
  end

  role :fulfillment do
    can %i[index show ship], :orders
    can :stock, :parts
  end

  role :support_desk, label: 'Support' do
    can :show, %i[orders customers]
  end

  signed_in do
    can :session, :users
  end

  anyone do
    can :create, :webhooks
  end
end

class SpecAbilityApplicationController < BeltController::Base
  authorize_with SpecAbility
end

class SpecAbilityOrdersController < SpecAbilityApplicationController
  ability_resource :orders

  def show
    @ok = true
  end

  def destroy
    @gone = true
  end

  def ship
    authorize!(:stock, :parts)
    @shipped = can?(:destroy)
  end
end

class SpecAbilityUsersController < SpecAbilityApplicationController
  ability_resource :users

  def session
    @ability = current_ability.as_json
  end
end

class SpecAbilityWebhooksController < SpecAbilityApplicationController
  ability_resource :webhooks

  def create
    @taken = true
  end

  def destroy
    @gone = true
  end
end

class SpecAbilityPingsController < SpecAbilityApplicationController
  skip_authorization only: %i[show]

  def show
    @pong = true
  end

  def create
    @made = true
  end
end

module SpecAbilityAdmin
  class LineItemsController < SpecAbilityApplicationController; end
end

class SpecAbilityLiveRolesController < SpecAbilityOrdersController
  def current_roles
    [:fulfillment]
  end
end

RSpec.describe Belt::Ability do
  describe 'the roles a class declares' do
    it 'lists them in the order declared, with their groups and labels' do
      expect(SpecAbility.roles).to eq(%i[admin fulfillment support_desk])
      expect(SpecAbility.groups).to eq(%w[admins fulfillment support_desk])
      expect(SpecAbility.group_for(:admin)).to eq('admins')
      expect(SpecAbility.group_for('fulfillment')).to eq('fulfillment')
      expect(SpecAbility.label(%i[fulfillment admin])).to eq('Admin and Fulfillment')
      expect(SpecAbility.label(:support_desk)).to eq('Support')
    end

    it 'knows a role from a stranger' do
      expect(SpecAbility.role?('admin')).to be(true)
      expect(SpecAbility.role?(:owner)).to be(false)
      expect { SpecAbility.group_for(:owner) }.to raise_error(KeyError)
    end

    it 'turns Cognito groups into roles and ignores groups no role is behind' do
      expect(SpecAbility.roles_for_groups(%w[fulfillment customers admins])).to eq(%i[admin fulfillment])
      expect(SpecAbility.roles_for_groups(['admin'])).to eq([])
      expect(SpecAbility.roles_for_groups(nil)).to eq([])
    end

    it 'refuses the same role twice, and a can with nothing in it' do
      expect { Class.new(described_class) { 2.times { role(:admin) } } }.to raise_error(ArgumentError, /already/)
      expect { Class.new(described_class) { role(:admin) { can [], :orders } } }.to raise_error(ArgumentError)
    end

    it 'keeps one class from leaking into another' do
      other = Class.new(described_class) { role(:viewer) { can :show, :orders } }

      expect(other.roles).to eq([:viewer])
      expect(described_class.roles).to eq([])
      expect(SpecAbility.role?(:viewer)).to be(false)
    end
  end

  describe 'what a person may do' do
    it 'is nothing until a can says so' do
      expect(SpecAbility.new([:fulfillment]).can?(:destroy, :orders)).to be(false)
      expect(SpecAbility.new([:fulfillment]).can?(:index, :kits)).to be(false)
      expect(SpecAbility.new([:fulfillment]).cannot?(:index, :kits)).to be(true)
      expect(SpecAbility.new([]).can?(:show, :orders)).to be(false)
    end

    it 'is what the role lists' do
      ability = SpecAbility.new(['fulfillment'])

      expect(ability.can?(:ship, :orders)).to be(true)
      expect(ability.can?('stock', 'parts')).to be(true)
    end

    it 'is everything for manage all' do
      expect(SpecAbility.new([:admin]).can?(:anything, :anywhere)).to be(true)
    end

    it 'reads manage on one resource and one action on all' do
      ability = Class.new(described_class) do
        role(:buyer) { can :manage, :purchases }
        role(:reader) { can :index, :all }
      end

      expect(ability.allowed?([:buyer], :destroy, :purchases)).to be(true)
      expect(ability.allowed?([:buyer], :destroy, :orders)).to be(false)
      expect(ability.allowed?([:reader], :index, :orders)).to be(true)
      expect(ability.allowed?([:reader], :show, :orders)).to be(false)
    end

    it 'adds up across roles' do
      ability = SpecAbility.new(%i[fulfillment support_desk])

      expect(ability.can?(:ship, :orders)).to be(true)
      expect(ability.can?(:show, :customers)).to be(true)
      expect(ability.can?(:destroy, :customers)).to be(false)
    end

    it 'drops roles the class never declared' do
      ability = SpecAbility.new(%w[owner fulfillment])

      expect(ability.roles).to eq([:fulfillment])
      expect(ability.role?(:fulfillment)).to be(true)
      expect(ability.role?(:owner)).to be(false)
    end

    it 'lets any signed-in person do what signed_in lists, and anyone at all what anyone lists' do
      expect(SpecAbility.new([]).can?(:session, :users)).to be(true)
      expect(SpecAbility.public?(:session, :users)).to be(false)
      expect(SpecAbility.public?(:create, :webhooks)).to be(true)
      expect(SpecAbility.public?(:destroy, :webhooks)).to be(false)
    end
  end

  describe '#as_json' do
    it 'is the roles, their label and what they add up to' do
      expect(SpecAbility.new(%i[support_desk fulfillment]).as_json).to eq(
        roles: %w[fulfillment support_desk],
        label: 'Fulfillment and Support',
        can: { 'webhooks' => ['create'], 'users' => ['session'], 'orders' => %w[index show ship],
               'parts' => ['stock'], 'customers' => ['show'] }
      )
    end

    it 'says manage all for someone who may do everything' do
      expect(SpecAbility.new([:admin]).as_json[:can]).to include('all' => ['manage'])
    end
  end

  describe 'in a controller' do
    def call(klass, action, claims)
      event = claims ? { 'requestContext' => { 'authorizer' => { 'claims' => claims } } } : {}
      response = klass.new(event: event, body: {}).dispatch(action)
      [response[:statusCode], JSON.parse(response[:body])]
    end

    let(:admin) { { 'sub' => 'a', 'cognito:groups' => ['admins'] } }
    let(:packer) { { 'sub' => 'p', 'cognito:groups' => ['fulfillment'] } }
    let(:nobody) { { 'sub' => 'n' } }

    it 'runs an action the caller may do' do
      expect(call(SpecAbilityOrdersController, :show, packer)).to eq([200, { 'ok' => true }])
      expect(call(SpecAbilityOrdersController, :destroy, admin)).to eq([200, { 'gone' => true }])
    end

    it 'is a 403 for an action nothing allows, and the action does not run' do
      expect(call(SpecAbilityOrdersController, :destroy, packer)).to eq([403, { 'error' => 'Forbidden' }])
      expect(call(SpecAbilityOrdersController, :show, nobody).first).to eq(403)
    end

    it 'is a 401, not a 403, when nobody is signed in' do
      expect(call(SpecAbilityOrdersController, :show, nil).first).to eq(401)
    end

    it 'lets a signed-in person with no role reach what signed_in lists, and nobody else' do
      status, body = call(SpecAbilityUsersController, :session, nobody)

      expect(status).to eq(200)
      expect(body['ability']).to include('roles' => [], 'label' => '', 'can' => include('users' => ['session']))
      expect(call(SpecAbilityUsersController, :session, nil).first).to eq(401)
    end

    it 'lets a request with no sign-in reach what anyone lists, and only that' do
      expect(call(SpecAbilityWebhooksController, :create, nil)).to eq([200, { 'taken' => true }])
      expect(call(SpecAbilityWebhooksController, :destroy, nil).first).to eq(401)
    end

    it 'leaves skipped actions unchecked and keeps the rest closed' do
      expect(call(SpecAbilityPingsController, :show, nil)).to eq([200, { 'pong' => true }])
      expect(call(SpecAbilityPingsController, :create, packer).first).to eq(403)
    end

    it 'answers can? and authorize! inside an action, about this controller unless told otherwise' do
      expect(call(SpecAbilityOrdersController, :ship, packer)).to eq([200, { 'shipped' => false }])
      expect(call(SpecAbilityOrdersController, :ship, admin)).to eq([200, { 'shipped' => true }])
    end

    it 'names a controller by its class, whatever module it is in' do
      expect(SpecAbilityAdmin::LineItemsController.ability_resource).to eq(:line_items)
      expect(SpecAbilityOrdersController.ability_resource).to eq(:orders)
    end

    it 'carries the action, resource and roles on the error, for an app that rescues it' do
      event = { 'requestContext' => { 'authorizer' => { 'claims' => packer } } }
      subject = SpecAbilityOrdersController.new(event: event, body: {})

      expect { subject.authorize!(:destroy) }.to raise_error(Belt::Authentication::NotAuthorized) { |error|
        expect([error.action, error.resource, error.roles]).to eq([:destroy, :orders, [:fulfillment]])
      }
    end

    it 'takes the roles from current_roles, so an app can look them up its own way' do
      expect(call(SpecAbilityLiveRolesController, :show, nobody)).to eq([200, { 'ok' => true }])
      expect(call(SpecAbilityLiveRolesController, :destroy, admin).first).to eq(403)
    end

    it 'never puts the roles or the ability in a response body' do
      _status, body = call(SpecAbilityOrdersController, :show, packer)

      expect(body.keys).to eq(['ok'])
    end

    it 'refuses anything but a Belt::Ability' do
      expect { Class.new(BeltController::Base) { authorize_with String } }.to raise_error(ArgumentError)
    end

    context 'with no ability switched on' do
      let(:plain) do
        Class.new(BeltController::Base) do
          def self.name = 'SpecPlainController'

          def show
            @allowed = can?(:show)
          end
        end
      end

      it 'checks nothing, signed in or not' do
        expect(call(plain, :show, nil)).to eq([200, { 'allowed' => false }])
        expect(call(plain, :show, packer).first).to eq(200)
      end

      it 'has no roles and no ability' do
        subject = plain.new(event: {}, body: {})

        expect(plain.ability_class).to be_nil
        expect(subject.current_roles).to eq([])
        expect(subject.current_ability).to be_nil
        expect { subject.authorize!(:show) }.to raise_error(Belt::Authentication::NotAuthenticated)
      end
    end
  end
end
