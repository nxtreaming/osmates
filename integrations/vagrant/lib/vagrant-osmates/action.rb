require "vagrant/action/builder"
require_relative "errors"
require_relative "action/create"
require_relative "action/configure"
require_relative "action/forward_ports"
require_relative "action/start"
require_relative "action/stop"
require_relative "action/snapshots"
require_relative "action/ssh"
require_relative "action/export_disk"

module VagrantPlugins
  module OSMates
    module Action
      include ::Vagrant::Action::Builtin

      NOT_CREATED = "The machine is not created. Run `vagrant up` to make it.".freeze
      NOT_RUNNING = "The machine is not running. Run `vagrant up` to start it.".freeze

      def self.builder
        ::Vagrant::Action::Builder.new.tap do |b|
          b.use TranslateErrors
          yield b
        end
      end

      def self.action_up
        builder do |b|
          b.use Call, IsState, :not_created do |env, b2|
            b2.use HandleBox if env[:result]
          end
          b.use ConfigValidate
          b.use Call, IsState, :not_created do |env, b2|
            b2.use Create if env[:result]
          end
          b.use action_start
        end
      end

      def self.action_start
        builder do |b|
          b.use ConfigValidate
          b.use Call, IsState, :running do |env, b2|
            if env[:result]
              b2.use action_provision
              next
            end
            b2.use Call, IsState, :suspended do |env2, b3|
              if env2[:result]
                b3.use action_resume
                next
              end
              b3.use Call, IsState, :paused do |env3, b4|
                b4.use(env3[:result] ? Resume : action_boot)
              end
            end
          end
        end
      end

      def self.action_boot
        builder do |b|
          b.use Provision
          b.use Configure
          b.use EnvSet, port_collision_repair: true
          b.use PreparePortCollisions
          b.use HandleForwardedPortCollisions
          b.use ForwardPorts
          b.use SyncedFolderCleanup
          b.use SyncedFolders
          b.use Start
          b.use GrantKey
          b.use WaitForCommunicator, %i[starting running]
          b.use SetHostname
        end
      end

      def self.action_resume
        builder do |b|
          b.use ConfigValidate
          b.use Call, IsState, :not_created do |env, b2|
            raise ::Vagrant::Errors::VMNotCreatedError if env[:result]
          end
          b.use EnvSet, port_collision_repair: false
          b.use PreparePortCollisions
          b.use HandleForwardedPortCollisions
          b.use Provision
          b.use Start
          b.use WaitForCommunicator, %i[starting running]
        end
      end

      def self.action_halt
        builder do |b|
          b.use ConfigValidate
          b.use Call, IsState, :not_created do |env, b2|
            if env[:result]
              b2.use Message, NOT_CREATED
              next
            end
            b2.use Stop
          end
        end
      end

      def self.action_reload
        builder do |b|
          b.use ConfigValidate
          b.use Call, IsState, :not_created do |env, b2|
            if env[:result]
              b2.use Message, NOT_CREATED
              next
            end
            b2.use action_halt
            b2.use action_start
          end
        end
      end

      def self.action_destroy
        builder do |b|
          b.use Call, IsState, :not_created do |env, b2|
            if env[:result]
              b2.use Message, NOT_CREATED
              next
            end
            b2.use Call, DestroyConfirm do |env2, b3|
              unless env2[:result]
                b3.use Message, "The machine stays, since the confirmation was declined."
                next
              end
              b3.use ConfigValidate
              b3.use ProvisionerCleanup, :before
              b3.use Destroy
              b3.use SyncedFolderCleanup
            end
          end
        end
      end

      def self.action_provision
        builder do |b|
          b.use ConfigValidate
          b.use Call, IsState, :not_created do |env, b2|
            if env[:result]
              b2.use Message, NOT_CREATED
              next
            end
            b2.use Call, IsState, :running do |env2, b3|
              if env2[:result]
                b3.use Provision
              else
                b3.use Message, NOT_RUNNING
              end
            end
          end
        end
      end

      def self.action_suspend
        builder do |b|
          b.use ConfigValidate
          b.use Call, IsState, :not_created do |env, b2|
            if env[:result]
              b2.use Message, NOT_CREATED
              next
            end
            b2.use Suspend
          end
        end
      end

      def self.action_ssh
        running(SSHShell)
      end

      def self.action_ssh_run
        running(SSHCommand)
      end

      def self.running(middleware)
        builder do |b|
          b.use ConfigValidate
          b.use Call, IsState, :not_created do |env, b2|
            raise ::Vagrant::Errors::VMNotCreatedError if env[:result]
            b2.use Call, IsState, :running do |env2, b3|
              raise ::Vagrant::Errors::VMNotRunningError unless env2[:result]
              b3.use middleware
            end
          end
        end
      end

      def self.created
        builder do |b|
          b.use ConfigValidate
          b.use Call, IsState, :not_created do |env, _b2|
            raise ::Vagrant::Errors::VMNotCreatedError if env[:result]
          end
          yield b
        end
      end

      def self.action_snapshot_save
        created { |b| b.use SnapshotSave }
      end

      def self.action_snapshot_delete
        created { |b| b.use SnapshotDelete }
      end

      def self.action_snapshot_restore
        created do |b|
          b.use EnvSet, force_halt: true
          b.use action_halt
          b.use SnapshotRestore
          b.use Call, IsEnvSet, :snapshot_delete do |env, b2|
            b2.use action_snapshot_delete if env[:result]
          end
          b.use Call, IsEnvSet, :snapshot_start do |env, b2|
            b2.use action_start if env[:result]
          end
        end
      end

      def self.action_package
        created do |b|
          b.use ::Vagrant::Action::General::PackageSetupFolders
          b.use ::Vagrant::Action::General::PackageSetupFiles
          b.use action_halt
          b.use ::Vagrant::Action::General::Package
          b.use ExportDisk
        end
      end
    end
  end
end
