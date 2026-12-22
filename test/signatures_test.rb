# frozen_string_literal: true

require "test_helper"
require "rbs"

module Resque
  module Mcp
    class SignaturesTest < Minitest::Test
      SIG_DIR = Pathname(File.expand_path("../sig", __dir__))

      def test_declared_methods_match_the_public_methods
        refute_empty declared_types
        declared_types.each do |type|
          mod = constant(type)
          assert_equal public_methods_of(mod), declared_methods(type, builder.build_instance(type)), "#{type} instance methods"
          assert_equal public_methods_of(mod.singleton_class), declared_methods(type, builder.build_singleton(type)), "#{type} class methods"
        end
      end

      def test_declared_constants_exist
        names = environment.constant_decls.keys.select { |name| ours?(name) }
        refute_empty names
        names.each { |name| assert constant(name), "#{name} is declared but not defined" }
      end

      private

      def environment
        @environment ||= begin
          loader = RBS::EnvironmentLoader.new
          loader.add(path: SIG_DIR)
          RBS::Environment.from_loader(loader).resolve_type_names
        end
      end

      def builder
        @builder ||= RBS::DefinitionBuilder.new(env: environment)
      end

      def declared_types
        environment.class_decls.keys.select { |name| ours?(name) }
      end

      def ours?(name)
        name.to_s.start_with?("::Resque::Mcp")
      end

      def constant(name)
        Object.const_get(name.to_s.delete_prefix("::"))
      end

      def declared_methods(type, definition)
        definition.methods.select { |_, method| method.defined_in == type && method.public? }.keys.sort
      end

      # `rake rbs:test` wraps methods in aliases carrying this marker.
      def public_methods_of(mod)
        mod.public_instance_methods(false)
          .reject { |name| name.to_s.include?("__RBS_TEST_") || added_by_isolate_namespace?(mod, name) }
          .sort
      end

      def added_by_isolate_namespace?(mod, name)
        mod.instance_method(name).source_location&.first.to_s.end_with?("/rails/engine.rb")
      end
    end
  end
end
