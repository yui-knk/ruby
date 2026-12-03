# frozen_string_literal: true

module ParserSupport
  module_function

  # Determines whether the Prism compiler is being used in the current process,
  # including parse3.y, which supplies Prism nodes to the same compiler.
  def prism_enabled?
    [:prism, :"parse3.y"].include?(RubyVM::InstructionSequence.compile("").to_a[4][:parser])
  end

  # Determines whether or not Prism would be used by a subprocess. This is
  # necessary because some tests run in subprocesses, and we need to know if we
  # expect Prism to be used by those tests. This happens if Prism is configured
  # as the default parser.
  def prism_enabled_in_subprocess?
    EnvUtil.invoke_ruby(["-v"], "", true, false)[0].include?("+PRISM")
  end
end
