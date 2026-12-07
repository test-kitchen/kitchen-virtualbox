# Copyright 2026 Dan Webb
# SPDX-License-Identifier: Apache-2.0

require "ipaddr" unless defined?(IPAddr)
require "socket" unless defined?(Socket)

module Kitchen
  module Driver
    module VirtualboxNetwork
      private

      def configured_forward_ports
        forward = config[:port_forward]
        return if forward.nil?

        ports = forward.values_at(:host_port, :guest_port) if forward.is_a?(Hash)
        unless ports && ports.all? { |port| port.is_a?(Integer) && (1..65535).cover?(port) }
          raise ActionFailed, "VirtualBox driver.port_forward requires integer host_port and guest_port in 1..65535"
        end

        ports
      end

      def private_network_settings
        network = config[:private_network]
        address = config[:private_address]
        unless network.nil? || (network.is_a?(String) && /\A[a-zA-Z0-9][a-zA-Z0-9_.-]*\z/.match?(network))
          raise ActionFailed, "VirtualBox driver.private_network requires an internal network name using letters, digits, dots, underscores or hyphens"
        end
        unless address.nil? || (network && address.is_a?(String) && %r{\A[\d.]+/(?:[1-9]|[12][0-9]|3[0-2])\z}.match?(address) && IPAddr.new(address).ipv4?)
          raise ActionFailed, "VirtualBox driver.private_address requires an IPv4 CIDR address and driver.private_network"
        end

        if winrm? && network
          raise ActionFailed, "VirtualBox private networking requires the SSH transport"
        end

        [network, address]
      rescue IPAddr::InvalidAddressError
        raise ActionFailed, "VirtualBox driver.private_address requires a valid IPv4 CIDR address"
      end

      def verify_private_settings(state, actual_network, network, address)
        applied = state.values_at(:virtualbox_private_network, :virtualbox_private_address)
        pending = state[:virtualbox_pending_private_settings]
        # A command may fail before changing the NIC or after VirtualBox has applied it.
        recorded = [applied, pending].compact.find { |settings| actual_network && settings.first == actual_network }
        return if recorded.nil? || recorded == [network, address]

        raise ActionFailed, "VirtualBox VM has different private networking settings. Run kitchen destroy and then kitchen create."
      end

      def verify_network_adapters(state, info, network, address)
        if winrm? && info.any? { |key, value| /\Anic(?:[2-9]|[1-9]\d+)\z/.match?(key) && value != "none" }
          raise ActionFailed, "VirtualBox WinRM requires a box with only its first network adapter enabled"
        end

        verify_private_settings(state, private_adapter_network(info), network, address)
      end

      def recover_running_network(state, info, forward_ports, network)
        rule_name, rule_prefix, guest_port = transport_forwarding_settings
        forwarding = forwarding_rules(info)
        rule = forwarding.find { |value| value.start_with?(rule_prefix) }
        unless rule && (!winrm? || rule.end_with?(",,#{guest_port}"))
          raise ActionFailed, "Running VirtualBox VM is missing its #{rule_name} forwarding rule for the configured transport. Run kitchen destroy before changing the transport or its guest port."
        end

        port = Integer(rule.split(",").fetch(3))
        if state[:virtualbox_restore_pending] && (state[:port] != port || info["nic1"] != "nat" || rule != "#{rule_prefix}#{port},,#{guest_port}")
          raise ActionFailed, "Shut down the restored VirtualBox VM before running kitchen create"
        end

        actual_forward = forwarding.find { |value| value.start_with?("kitchen-forward,") }
        private_mismatch = network && (private_adapter_network(info) != network || !extra_private_adapters(info).empty?)
        if actual_forward != service_forwarding_rule(forward_ports) || private_mismatch
          raise ActionFailed, "Running VirtualBox VM has different networking settings. Run kitchen destroy and then kitchen create."
        end

        state[:port] = port
      end

      def configure_offline_network(uuid, state, info, forward_ports, network, address, adapters)
        _, rule_prefix, guest_port = transport_forwarding_settings
        forwarding_rules(info).each do |existing_rule|
          vbox("modifyvm", uuid, "--nat-pf1", "delete", existing_rule.split(",").first)
        end
        options = ["--nic1", "nat", "--nat-pf1", "#{rule_prefix}#{state[:port]},,#{guest_port}"]
        options.push("--vrde", "off", "--nat-localhostreachable1", "off") if winrm?
        service_rule = service_forwarding_rule(forward_ports)
        options.push("--nat-pf1", service_rule) if service_rule
        vbox("modifyvm", uuid, *options)
        return unless network

        state[:virtualbox_pending_private_settings] = [network, address]
        checkpoint(state)
        options = ["--intnet2", network, "--nic2", "intnet", "--cable-connected2", "on"]
        adapters.each { |key| options.push("--#{key}", "none") }
        vbox("modifyvm", uuid, *options)
      end

      def record_network_endpoint(state, network, address, booting:)
        state[:hostname] = "127.0.0.1"
        record_private_settings(state, network, address)
        checkpoint_restore(state) if booting && state[:virtualbox_restore_pending]
      end

      def transport_forwarding_settings
        rule_name = winrm? ? "kitchen-winrm" : "kitchen-ssh"
        [rule_name, "#{rule_name},tcp,127.0.0.1,", instance.transport[:port] || 22]
      end

      def service_forwarding_rule(ports)
        host_port, guest_port = ports
        "kitchen-forward,tcp,127.0.0.1,#{host_port},,#{guest_port}" if host_port
      end

      def private_adapter_network(info)
        info["intnet2"] if info["nic2"] == "intnet"
      end

      def extra_private_adapters(info)
        info.keys.grep(/\Anic[3-8]\z/).reject { |key| info[key] == "none" }
      end

      def clone_adapter_options(info, keep_private_adapter:)
        options = %w{--nic-trace1 off --nic1 nat --cable-connected1 on}
        info.each do |key, value|
          adapter = /\Anic([0-9]+)\z/.match(key)
          next unless adapter && adapter[1].to_i > 1 && value != "none"
          next if key == "nic2" && keep_private_adapter

          options.push("--#{key}", "none")
        end
        options
      end

      def record_private_settings(state, network, address)
        pending = state.delete(:virtualbox_pending_private_settings)
        return if !pending && state.values_at(:virtualbox_private_network, :virtualbox_private_address) == [network, address]

        if network
          state[:virtualbox_private_network] = network
          state[:virtualbox_private_address] = address
        else
          state.delete(:virtualbox_private_network)
          state.delete(:virtualbox_private_address)
        end
        checkpoint(state)
      end

      def select_transport_port(state, forward_ports)
        forwarded_port, = forward_ports
        state[:port] = available_transport_port(forwarded_port)
      end

      def available_transport_port(forwarded_port)
        TCPServer.open("127.0.0.1", 0) do |socket|
          port = socket.addr[1]
          return port unless forwarded_port

          if port == forwarded_port
            return TCPServer.open("127.0.0.1", 0) { |other| other.addr[1] }
          end

          TCPServer.open("127.0.0.1", forwarded_port, &:close)
          port
        end
      rescue Errno::EADDRINUSE, Errno::EACCES => e
        raise ActionFailed, "Could not bind VirtualBox port forward on 127.0.0.1:#{forwarded_port}: #{e.message}"
      end

      def configure_private_address(connection, uuid, address)
        mac = vm_info(uuid)["macaddress2"]
        unless mac && /\A\h{12}\z/.match?(mac)
          raise ActionFailed, "VirtualBox did not report a MAC address for the private adapter"
        end

        formatted_mac = mac.downcase.scan(/../).join(":")
        connection.execute(<<~SH)
          set -eu
          for device in /sys/class/net/*; do
            [ "$(cat "$device/address")" = "#{formatted_mac}" ] || continue
            iface=${device##*/}
            elevate=
            [ "$(id -u)" -eq 0 ] || elevate="sudo -n"
            $elevate ip link set dev "$iface" up
            $elevate ip -4 address replace #{address} dev "$iface"
            exit 0
          done
          echo "VirtualBox private adapter #{formatted_mac} is missing in the guest" >&2
          exit 1
        SH
      end

      def winrm?
        defined?(Kitchen::Transport::Winrm) && instance.transport.is_a?(Kitchen::Transport::Winrm)
      end

      def forwarding_rules(info)
        info.select { |key, _| key.start_with?("Forwarding(") }.values
      end
    end
  end
end
