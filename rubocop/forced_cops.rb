# frozen_string_literal: true

# standard ignores attempts to re-enable cops it disables; subclassing them
# under another name gets around that.
module RuboCop
  module Cop
    module ForcedCops
      class ClassStructure < RuboCop::Cop::Layout::ClassStructure
      end

      class UselessConstantScoping < RuboCop::Cop::Lint::UselessConstantScoping
      end

      class NumberedParameters < RuboCop::Cop::Style::NumberedParameters
      end

      class EndlessMethod < RuboCop::Cop::Style::EndlessMethod
      end

      class OneClassPerFile < RuboCop::Cop::Style::OneClassPerFile
      end
    end
  end
end
