# frozen_string_literal: true
require 'test/unit'
require 'tempfile'
require 'tmpdir'

class TestParse3 < Test::Unit::TestCase
  def dump(parser, arguments, input = '')
    output, error, status = EnvUtil.invoke_ruby(
      ['--disable-gems', "--parser=#{parser}", '--dump=parsetree', *arguments],
      input, true, true
    )
    assert_predicate(status, :success?, error)
    assert_equal('', error)
    output
  end

  def assert_same_tree(source)
    arguments = ['-e', source]
    assert_equal(dump('prism', arguments), dump('parse3.y', arguments), source.inspect)
  end

  def test_syntax_tree_does_not_match_another_parsers_node_ids
    assert_separately(['--parser=parse3.y'], <<~'RUBY')
      RubyVM.keep_script_lines = true
      block = eval('proc { :ok }')
      assert_nil block.syntax_tree
      assert_equal :SCOPE, RubyVM::AbstractSyntaxTree.parse('proc { :ok }').type
    RUBY
  end

  def test_literals
    ['', "\n", '# comment', 'nil', 'true; false', '0', '1', '123_456',
     '0b101', '0o123', '0123', '0xABC', '0d123', '18446744073709551616000',
     '+1', '+0xABC', '+0b101', '+0123', "\xEF\xBB\xBF1"].each do |source|
      assert_same_tree(source)
    end
  end

  def test_numeric_literal_values
    ['0r', '0_0', '0B1_0', '0D1_0', '0XDE_AD', '0xFer', '0b10r',
     '1_2.5_0', '1e2', '1E+2', '1e-2', '1.25r', '2ri', '0xFEri',
     '1.25i', '1.25ri', '1e2i', '+1.25ri', '0.0ri'].each do |source|
      assert_same_tree(source)
    end
  end

  def test_numeric_literal_locations
    ["\t0xff; 1_000\r\n  1.25r; 2ri\r\n", "\xEF\xBB\xBF+0xFEri\n",
     '  1.25ri', '"#{0xFEri}:#{1.25r}"', "<<TEXT\n\#{1.25ri}\nTEXT\n",
     "1.25ri\n  .to_s", "[<<TEXT, 1.25ri]\nbody\nTEXT\n"].each do |source|
      assert_same_tree(source)
    end
  end

  def test_calls
    ['foo', 'foo!', 'foo()', 'foo(1)', 'foo(1, nil, true)',
     'foo(bar(1), baz())', '1.foo', 'foo.bar', 'foo.bar(1, 2).baz()'].each do |source|
      assert_same_tree(source)
    end
  end

  def test_nested_argument_lists_with_gc
    source = 'foo(1, ' * 100 + 'nil' + ')' * 100
    expected = dump('prism', ['-e', source])
    output, error, status = EnvUtil.invoke_ruby(
      [{'RUBY_GC_HEAP_INIT_BYTES' => '409600', 'RUBY_GC_HEAP_GROWTH_FACTOR' => '1.0'},
       '--disable-gems', '--parser=parse3.y', '--dump=parsetree', '-e', source],
      '', true, true
    )
    assert_predicate(status, :success?, error)
    assert_equal('', error)
    assert_equal(expected, output)
  end

  def test_large_argument_and_array_lists
    elements = (1..257).to_a.join(', ')
    assert_same_tree("foo(#{elements}); [#{elements}]")
  end

  def test_parameter_value_shapes
    ['def f(a = a, b: b, c:, **kw, &block); end',
     'foo { |(a, *b), c = 1, d:, e: 2, **kw; local| a; b }',
     'def f(**nil); end; def g(&nil); end'].each do |source|
      assert_same_tree(source)
    end
  end

  def test_cooked_heredoc_with_delayed_token
    assert_same_tree("<<-TEXT.chomp # comment\r\n  a\\tb\r\nTEXT\r\n")
  end

  def test_operators
    ['1 + 2 * 3', '1 - 2 - 3', '12 / 3 % 2', 'foo(1 + 2, 3 * 4)'].each do |source|
      assert_same_tree(source)
    end
  end

  def test_logical_operators
    ['a && b && c', 'a || b || c', 'a and b and c', 'a or b or c',
     '(a && b) && c', 'a && (b && c)', 'a || b && c'].each do |source|
      assert_same_tree(source)
    end

    %w[&& || and or].each do |operator|
      source = "def f(v); v #{operator} (return :stopped); :done; end; p [f(false), f(true)]"
      expected = %w[&& and].include?(operator) ? '[:done, :stopped]' : '[:stopped, :done]'
      assert_same_tree(source)
      assert_in_out_err(['--parser=parse3.y', '-e', source], '', [expected], [])
    end
  end

  def test_nested_flip_flop
    assert_separately(['--parser=parse3.y'], <<~'RUBY')
      selected = (0..4).select { |i| true if ((i == 1)..(i == 2))..(i == 3) }
      assert_equal [1, 2, 3, 4], selected
    RUBY
  end

  def test_binary_operator_void_values
    sources = %w[+ =~ !~].flat_map do |operator|
      ["def f; (return) #{operator} 1; end", "def f; 1 #{operator} (return); end"]
    end
    sources.concat(%w[&& || and or].map {|operator| "def f; (return) #{operator} true; end" })
    sources.each do |source|
      _, error, status = EnvUtil.invoke_ruby(['--disable-gems', '--parser=parse3.y', '-c', '-e', source], '', true, true)
      assert_not_predicate(status, :success?, source)
      assert_match(/void value expression/, error, source)
    end
  end

  def test_comparison_chain_warnings
    ['a < b < c', 'a <= b > c'].each do |expression|
      assert_in_out_err(['--parser=parse3.y', '-cw', '-e', "p(#{expression})"], '', ['Syntax OK'],
                        /comparison '[<>]' after comparison/)
    end
    ['a << b < c', 'a >> b > c', 'a.<(b) < c', '(a < b) < c'].each do |expression|
      assert_in_out_err(['--parser=parse3.y', '-cw', '-e', "p(#{expression})"], '', ['Syntax OK'], [])
    end
  end

  def test_plain_begin_in_condition
    assert_in_out_err(['--parser=parse3.y', '-cw'], "if ((begin 1 end)..2); end\n",
                      ['Syntax OK'], ['-:1: warning: literal in flip-flop',
                                      '-:1: warning: integer literal in flip-flop'], success: true)
    assert_in_out_err(['--parser=parse3.y', '-e', '$_ = "miss"; puts :hit if begin /x/ end; puts :done'],
                      '', ['done'], [], success: true)
  end

  def test_else_without_rescue_recovery
    source = "if begin /x/; else /z/; end; end\n"
    assert_in_out_err(['--parser=parse3.y', '-cw'], source, success: false) do |out, err, status|
      assert_empty out
      assert_equal 1, status.exitstatus
      assert_equal ['-:1: warning: regex literal in condition'], err.grep(/warning:/)
      assert_match(/else without rescue is useless \(SyntaxError\)/, err[1])
    end
  end

  def test_match_and_capture_operators
    ['/(?<x>a)/ =~ s; x', 's =~ /(?<x>a)/', '/(?<x>a)/ !~ s',
     'case x; in Integer => n; n; end',
     'case x; in [Integer => n, *] => ary; [n, ary]; end'].each do |source|
      assert_same_tree(source)
    end
    assert_in_out_err(['--parser=parse3.y', '-e', '/(?<x>a)/ =~ "a"; p x'], '', ['"a"'], [])
    assert_in_out_err(['--parser=parse3.y', '-e', 'case [1, 2]; in [Integer => n, *] => ary; p [n, ary]; end'],
                      '', ['[1, [1, 2]]'], [])
  end

  def test_static_regexp_validation
    {
      '/(?<=a*)/ =~ "x"' => 'invalid pattern in look-behind',
      'if false; /(?<X>\g<X>)/; end' => 'never ending recursion',
      '/[z-a]/ =~ "x"' => 'empty range in char class',
    }.each do |source, message|
      assert_in_out_err(['--parser=parse3.y', '-c'], source, success: false) do |out, err, status|
        assert_empty out
        assert_equal 1, status.exitstatus
        assert_equal 1, err.count { |line| line.include?(message) }, err.join("\n")
      end
    end
  end

  def test_unused_named_regexp_capture
    source = <<~'RUBY'
      def unused; /(?<a>x)/ =~ "x"; nil; end
      def used; /(?<a>x)/ =~ "x"; a; end
      p used
    RUBY
    assert_in_out_err(['--parser=parse3.y', '-w'], source, ['"x"'],
                      ['-:1: warning: assigned but unused variable - a'], success: true)
  end

  def test_method_name_ids
    %w[| ^ & <=> == === =~ !~ > >= < <= != << >> + - * / % ** ! ~ !@ ~@ +@ -@ [] []= `
       nil true false self __FILE__ __LINE__ __ENCODING__ class def end do in BEGIN END].each do |name|
      assert_same_tree("def #{name}(*args); end; alias renamed #{name}; undef #{name}; :#{name}; obj.#{name}")
    end
  end

  def test_identifier_ids_and_locations
    [
      'def self.名前(引数, 省略 = 引数, *残り, 必須:, 任意: 省略, **その他, &処理); ' \
        '->(要素; 一時) { {必須:, 任意:} }; end',
      'class C名前; C定数 = 1; @@変数 = 2; def 値; @変数 ||= @@変数; self&.値 += C定数; end; end',
      'alias $新 $旧; alias $一致 $&; [$新, $一致, $~, $0]',
      '名前 = 1; 名前 in ^名前; 名前 in {名前:}; obj&.名前(名前:); ::C名前::C定数'
    ].each do |source|
      assert_same_tree("# encoding: UTF-8\n#{source}")
    end
  end

  def test_locals
    ['a = 1; a', 'a = a', 'a = b = 1; b; a', 'a; a = 1; a',
     'a = 1; a = a + 2', 'a = 1; a(2)', 'foo(a = 1, a)',
     "# encoding: UTF-8\n\u3042 = 1; \u3042"].each do |source|
      assert_same_tree(source)
    end
  end

  def test_unused_local_variable_writes
    source = <<~RUBY
      def f
        reassigned = 1
        reassigned = 2
        captured = 1
        tap { captured = 2; nil }
        read = 1
        read = 2
        incremented = 1
        incremented += 1
        consumed = 1
        p(consumed = 2)
        p(read)
      end
    RUBY
    assert_in_out_err(['--parser=parse3.y', '-cw'], source, ['Syntax OK'],
                      ['-:2: warning: assigned but unused variable - reassigned',
                       '-:4: warning: assigned but unused variable - captured'], success: true)
  end

  def test_endless_method_line_events
    assert_separately(['--parser=parse3.y'], <<~'RUBY')
      source = <<~'SOURCE'
        def endless = 0
        def self.singleton_endless =
          0
        def regular; 0; end
        def explicit_begin = begin
          puts :first
          puts :second
        end
      SOURCE

      iseq = RubyVM::InstructionSequence.compile(source)
      assert_equal [[1, :line], [2, :line], [4, :line], [5, :line]], iseq.trace_points

      methods = {}
      iseq.each_child { |child| methods[child.label] = child.trace_points }
      assert_equal [[1, :call], [1, :return]], methods.fetch('endless')
      assert_equal [[2, :call], [3, :return]], methods.fetch('singleton_endless')
      assert_equal [[4, :call], [4, :line], [4, :return]], methods.fetch('regular')
      assert_equal [[5, :call], [6, :line], [7, :line], [8, :return]], methods.fetch('explicit_begin')
    RUBY
  end

  def test_locations
    ["\n# comment\na = 1\na + 2\n", ";;1;;2;\n", "a = 1\r\na + 2\r\n",
     "foo(\n1,\n2\n)\n", "#!/usr/bin/ruby\n1\n"].each do |source|
      assert_same_tree(source)
    end
  end

  def test_nested_control_flow_keyword_locations
    ["for x in [1]\n  1.times do\n  end\nend",
     'for x in [1] do; 1.times do; end; end',
     'for x in ["do", "in", "end"]; x; end',
     'for (a, b), c in xs; for d in ys do; end; end',
     'if a; if b then c end; end',
     'if a; b; elsif c; if d then e end; else; f; end',
     "if a\nthen b\nend",
     'unless a; if b then c end; end',
     'while a; f do; end; end',
     'until a do; f do; end; end',
     'f do; end while a',
     'begin; f do; end; end until a',
     'a ? (b ? c : d) : (e ? f : g)',
     'case a; when b; if c then d end; when e then f; end',
     'case a; in [b]; if c then d end; else; e; end',
     'class A; def f(x = (1 < 2)); end; end',
     'class A < B; class C < D; end; end',
     'module A; class << self; def f = -> {}; end; end',
     'begin; f; rescue E; g => x; if h then i end; end',
     'begin; f; rescue E => e then g; else; h; ensure; i; end',
     'f rescue (g rescue h)',
     'BEGIN { "BEGIN" }; END { "END" }'].each do |source|
      assert_same_tree(source)
    end
  end

  def test_elsif_does_not_inherit_another_branchs_then_location
    source = 'if a then b; elsif c; if d then e end; else; f; end'
    # Prism currently retains the preceding branch's "then" for this elsif.
    locations = dump('parse3.y', ['-e', source]).scan(/then_keyword_loc: (.*)/).flatten
    assert_equal ['(1,5)-(1,9) = "then"', 'nil', '(1,27)-(1,31) = "then"'], locations
  end

  def test_nested_operator_and_delimiter_locations
    ['foo(*bar(*baz))', 'foo(**bar(**baz))',
     'obj[(a = 1)] = [b = 2]', 'a, (b, *c), = xs',
     'foo { |(a, *b), c = ->(d) { d }; local| a }',
     'foo { |a = "|"; local| a }',
     'def f(a = (b = 1), **nil); end',
     'def (foo(bar)).baz(x = 1) = x',
     '->(a = -> {}) { a }', '->(a = proc do; end) do; a; end',
     'not foo(bar())', 'not(foo(bar()))', 'not()',
     'defined?(foo(bar()))', 'defined? foo(bar())',
     '(a..b)..(c..d)', 'A::B::C',
     'case xs; in [{a: [b, *c], **d}, *e]; end',
     'case xs; in [*, {a: [b, *c]}, *]; end',
     'case xs; in [{a:},]; end', 'case xs; in [a, b]; end',
     'case xs; in {a: {b:, **c}}; end',
     'case xs; in {a: [b, *c], **}; end',
     'case xs; in A(a: {b:}, **nil); end',
     'xs => [a, {b:}, *c]', 'xs in {a: {b:}}',
     '"#{foo({a: "}"})}"', '"#$global"',
     "foo(\n[1,\n2],\n{a: 3}\n)",
     "case xs; in [a,\nb,\n]; end"].each do |source|
      assert_same_tree(source)
    end
  end

  def test_statement_terminator_metadata
    ['()', '(;)', '(;;)', '(a)', '(;a)', '(a;)', '(;a;)',
     '(a;b)', '(foo(";"))', 'foo { ";" }', ';a',
     "(\na\n)", "(\n;a\n;)", "(a\n;)", "a\n;b",
     'a; (;b;); c', '(foo { a; })'].each do |source|
      assert_same_tree(source)
    end
  end

  def test_file_and_stdin
    source = "a = 1\na + 2\n"
    assert_equal(dump('prism', ['-'], source), dump('parse3.y', ['-'], source))
    Tempfile.create(['parse3', '.rb']) do |file|
      file.write(source)
      file.flush
      assert_equal(dump('prism', [file.path]), dump('parse3.y', [file.path]))
    end
  end

  def test_invalid_syntax
    ['a =', 'foo(', '1 +', '01_9', 'a[1, &b] = 2', 'a[key: 1] = 2',
     'foo { || it }', 'x = (return)', 'class << A; return; end',
     'END { break }', 'break', 'retry'].each do |source|
      assert_in_out_err(['--parser=parse3.y', '--dump=parsetree', '-e', source],
                        '', [], /SyntaxError|syntax error/, success: false)
    end
  end

  def test_syntax_families
    {
      '"a#{1}"' => /InterpolatedStringNode/,
      '1.5; 2r; 3i' => /ImaginaryNode/,
      '[1, *a]; {a: 1, **b}' => /AssocSplatNode/,
      'a, b = 1, 2; a += 1' => /MultiWriteNode/,
      'foo[1] ||= 2; foo.bar &&= 3' => /IndexOrWriteNode/,
      'foo&.bar(1)' => /safe_navigation/,
      'class A < B; def f(a, b=1, *r, c:, **k, &blk); a; end; end' => /DefNode/,
      'module A; class << self; def f = 1; end; end' => /SingletonClassNode/,
      'def self.f(...); g(...); end' => /ForwardingParameterNode/,
      'foo { |a; b| a }; ->(x) { x + 1 }' => /LambdaNode/,
      'foo { _1 }; foo { it }' => /NumberedParametersNode/,
      'if a; 1; elsif b; 2; else; 3; end; unless a; 1; end' => /UnlessNode/,
      'while a; break; end; until a; next; end; for a in [1]; a; end' => /ForNode/,
      'case a; when 1, 2; 3; else; 4; end' => /WhenNode/,
      'case a; in [b, *c]; b; else; nil; end' => /ArrayPatternNode/,
      'a in [b]; a => {b:}' => /MatchRequiredNode/,
      'case a; in "b":; b; end' => /HashPatternNode/,
      "obj.set \"foo\":\n1" => /SymbolNode/,
      '-> { _1 }; ->() {}; foo { || }' => /NumberedParametersNode/,
      'def f(&nil); end' => /NoBlockParameterNode/,
      'if /foo/; end; while a..b; end' => /FlipFlopNode/,
      '/(?<name>foo)/ =~ value; name' => /MatchWriteNode/,
      "# shareable_constant_value: literal\nA = 1" => /ShareableConstantNode/,
      'begin; f; rescue E => e; e; else; 1; ensure; 2; end' => /RescueNode/,
      'BEGIN { 1 }; END { 2 }; alias :a :b; undef :a' => /AliasMethodNode/,
      'def f; yield 1; super(2); end' => /YieldNode/,
      'a rescue retry' => /RetryNode/,
      'def f; -> { class << self; return; end }; end' => /ReturnNode/,
    }.each do |source, pattern|
      assert_match(pattern, dump('parse3.y', ['-e', source]), source)
      assert_same_tree(source)
    end
  end

  def test_literal_and_argument_metadata
    [":''", ':""', '%s::', '"\u0000"', '"\u0080"', '"\u{41 80}"',
     '"a" "b" "c"', "# frozen_string_literal: true\n\"a\" \"b\" \"c\"",
     "-\n42", '1..- 2', 'case a; when "b", "c"; end',
     'def f; yield(); yield(1, 2); end', 'foo(1, &block)',
     'while a in x: 1, do 1 end', 'for (a, b), c in xs; end'].each do |source|
      assert_same_tree(source)
    end
  end

  def test_heredoc_source_segments
    ["<<A+%s\nA\n\n", "<<~'  END'\na\nb\n  END\n",
     "<<~END\n  a\n    b\nEND\n", "<<~END\r\n  a\r\n  b\r\nEND\r\n"].each do |source|
      assert_same_tree(source)
    end
  end

  def test_execution_and_compilation
    assert_in_out_err(['--parser=parse3.y', '-e', 'a = 2; puts a + 3; puts eval("a + 4"); puts RubyVM::InstructionSequence.compile("6 * 7").eval'], '', %w[5 6 42], [])
  end

  def test_parser_option_order
    %w[parse.y prism parse3.y].each do |parser|
      assert_in_out_err(['--parser=parse3.y', "--parser=#{parser}", '-e', 'puts 1'], '', ['1'], [])
    end
  end

  def test_compiler_selection_and_binary_round_trip
    assert_in_out_err(['--parser=parse3.y'], <<~'RUBY', %w[parse3.y parse3.y parse3.y parse.y prism 42], [])
      iseq = RubyVM::InstructionSequence
      code = iseq.compile('proc { 42 }')
      puts code.to_a[4][:parser]
      restored = iseq.load_from_binary(code.to_binary)
      puts restored.to_a[4][:parser]
      child = restored.eval
      puts iseq.of(child).to_a[4][:parser]
      puts iseq.compile_parsey('1').to_a[4][:parser]
      puts iseq.compile_prism('1').to_a[4][:parser]
      puts child.call
    RUBY
  end

  def test_require_load_and_compile_file
    Dir.mktmpdir('parse3') do |directory|
      path = File.join(directory, 'fixture.rb')
      File.write(path, '$parse3_loaded = proc { 42 }')
      assert_in_out_err(['--parser=parse3.y', '-', path], <<~'RUBY', %w[true false parse3.y parse3.y parse3.y prism SCOPE 42], [])
        path = ARGV.fetch(0)
        iseq = RubyVM::InstructionSequence
        puts require(path)
        puts require(path)
        puts iseq.of($parse3_loaded).to_a[4][:parser]
        load(path, true)
        puts iseq.of($parse3_loaded).to_a[4][:parser]
        puts iseq.compile_file(path).to_a[4][:parser]
        puts iseq.compile_file_prism(path).to_a[4][:parser]
        puts RubyVM::AbstractSyntaxTree.parse_file(path).type
        puts $parse3_loaded.call
      RUBY
    end
  end

  def test_eval_binding_and_explicit_compilers
    assert_in_out_err(['--parser=parse3.y'], <<~'RUBY', %w[42 parse3.y parse3.y SCOPE], [])
      value = 40
      puts eval('value + 2', binding)
      puts RubyVM::InstructionSequence.of(eval('proc { value }')).to_a[4][:parser]
      puts RubyVM::InstructionSequence.of(Object.class_eval('proc { 1 }')).to_a[4][:parser]
      puts RubyVM::AbstractSyntaxTree.parse('value = 1').type
    RUBY
  end

  def test_command_line_loop
    assert_in_out_err(['--parser=parse3.y', '-ne', 'puts $_.upcase'], "a\nb\n", %w[A B], [])
    assert_in_out_err(['--parser=parse3.y', '-pe', '$_.upcase!'], "a\nb\n", %w[A B], [])
  end

  def test_stdin_data
    assert_in_out_err(['--parser=parse3.y', '-'], "puts DATA.read\n__END__\nhello\n", ['hello'], [])
  end

  def test_numbered_parameters_are_not_inherited_by_eval
    assert_in_out_err(['--parser=parse3.y'], <<~'RUBY', ['NameError'], [])
      begin
        1.times { _1; eval('_1') }
      rescue NameError => error
        puts error.class
      end
    RUBY
  end

  def test_operator_assignment_marks_local_as_used
    assert_in_out_err(['--parser=parse3.y', '-w', '-'], <<~'RUBY', ['1'], [])
      def increment
        i = 0
        [1].map { i += 1 }
      end
      puts increment
    RUBY
  end

  def test_block_local_declared_before_an_outer_local
    source = 'block = proc { value = 1; value }; value = 2; [block.call, value]'
    assert_same_tree(source)
    assert_in_out_err(['--parser=parse3.y', '-e', "p(begin; #{source}; end)"], '', ['[1, 2]'], [])
    assert_same_tree('proc { 1 in ^_1 }; proc { 1 in ^it }')
  end

  def test_source_lifetime_during_warmup
    Tempfile.create(['parse3', '.rb']) do |file|
      file.write("# long source\n" * 10_000 + 'proc { 42 }')
      file.flush
      assert_in_out_err(['--parser=parse3.y', '-', file.path], <<~'RUBY', ['ok'], [])
        GC.disable
        10.times { RubyVM::InstructionSequence.compile_file(ARGV.fetch(0)) }
        Process.warmup
        puts 'ok'
      RUBY
    end
  end
end
