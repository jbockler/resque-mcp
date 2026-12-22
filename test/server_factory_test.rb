# frozen_string_literal: true

require "test_helper"

module Resque
  module Mcp
    class ServerFactoryTest < Minitest::Test
      include ResqueTestHelpers

      # The :read_only preset trusts read_only_hint; a tool losing it would
      # silently fall out of that preset.
      def test_exactly_the_read_tools_are_annotated_read_only
        read_only = ServerFactory::TOOLS.select { |tool| tool.annotations_value&.read_only_hint == true }

        assert_equal %w[overview queue_stats worker_stats list_failures get_failure], read_only.map(&:tool_name)
      end

      def test_registers_only_the_enabled_tools
        with_tools([:read_only, :clear_failure]) do
          server = ServerFactory.build
          assert_equal %w[overview queue_stats worker_stats list_failures get_failure clear_failure],
            server.tools.keys
        end
      end
    end
  end
end
