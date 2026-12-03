#!/usr/bin/env ruby
# frozen_string_literal: true

require 'open3'
require 'optparse'
require 'rbconfig'

ruby = RbConfig.ruby
verbose = false
allow_parsey_differences = false
options = OptionParser.new do |opts|
  opts.banner = 'Usage: compare-parse3.rb [--ruby=RUBY] [--verbose] FILE_OR_DIRECTORY ...'
  opts.on('--ruby=RUBY', 'Interpreter containing parse3.y') {|value| ruby = value }
  opts.on('--verbose', 'Print differing dumps and diagnostics') { verbose = true }
  opts.on('--allow-parsey-differences', 'Report acceptance differences inherited from parse.y separately') do
    allow_parsey_differences = true
  end
end
options.parse!
abort options.to_s if ARGV.empty?

paths = ARGV.flat_map do |path|
  File.directory?(path) ? Dir.glob(File.join(path, '**', '*.{rb,txt}')).sort : path
end.uniq
abort 'No Ruby sources or fixtures found' if paths.empty?

matched = different = rejected = inherited = failed = 0
paths.each do |path|
  actual, error, status = Open3.capture3(
    {'RUBYOPT' => nil}, ruby, '--disable-gems', '--parser=parse3.y', '--dump=parsetree', path
  )
  expected, prism_error, prism_status = Open3.capture3(
    {'RUBYOPT' => nil}, ruby, '--disable-gems', '--parser=prism', '--dump=parsetree', path
  )
  if !status.success? && !prism_status.success? &&
     !status.signaled? && !prism_status.signaled? &&
     error.include?('SyntaxError') && prism_error.include?('SyntaxError')
    rejected += 1
  elsif status.success? && prism_status.success? && actual == expected
    matched += 1
  elsif status.success? && prism_status.success?
    different += 1
    warn "#{path}: AST mismatch"
    warn "Prism:\n#{expected}parse3.y:\n#{actual}" if verbose
  else
    if allow_parsey_differences && !status.success? && !status.signaled? &&
       error.include?('SyntaxError') && prism_status.success?
      _, parsey_error, parsey_status = Open3.capture3(
        {'RUBYOPT' => nil}, ruby, '--disable-gems', '--parser=parse.y', '-c', path
      )
      if !parsey_status.success? && !parsey_status.signaled? && parsey_error.include?('SyntaxError')
        inherited += 1
        warn "#{path}: rejected by parse.y and parse3.y; accepted by Prism"
        next
      end
    end
    failed += 1
    warn "#{path}: #{status.success? ? 'AST or acceptance mismatch' : "parse3 failed: #{status}"}"
    warn error unless error.empty?
    warn prism_error unless prism_error.empty?
    if verbose
      warn "Prism:\n#{expected}parse3.y:\n#{actual}"
    end
  end
end

puts "#{matched} matched, #{different} different, #{rejected} rejected by both, #{failed} failed"
puts "#{inherited} acceptance differences inherited from parse.y" if inherited.positive?
exit(failed.zero? && different.zero?)
