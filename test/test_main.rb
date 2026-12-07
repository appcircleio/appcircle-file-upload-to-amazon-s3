# frozen_string_literal: true

# ─── Coverage (must start before loading main.rb) ─────────────────────────────
unless defined?(Coverage) && Coverage.running?
  require 'coverage'
  Coverage.start
end

# ─── Dependencies ─────────────────────────────────────────────────────────────
require 'rspec'
require 'rspec/core/formatters/base_formatter'
require 'open3'
require 'fileutils'
require 'tmpdir'

MAIN_RB      = File.expand_path('../main.rb', __dir__)
PROJECT_ROOT = File.dirname(MAIN_RB)

require MAIN_RB

# ─── Custom Formatter ─────────────────────────────────────────────────────────
class ReadableFormatter < RSpec::Core::Formatters::BaseFormatter
  RSpec::Core::Formatters.register(
    self,
    :example_group_started,
    :example_group_finished,
    :example_passed,
    :example_failed,
    :example_pending,
    :dump_summary
  )

  PASS  = "\e[32;1m[ PASS ]\e[0m"
  FAIL  = "\e[31;1m[ FAIL ]\e[0m"
  ERROR = "\e[31;1m[ERROR ]\e[0m"
  SKIP  = "\e[33;1m[ SKIP ]\e[0m"

  DIVIDER     = "\e[90m#{'─' * 72}\e[0m"
  DIVIDER_FAT = "\e[90m#{'═' * 72}\e[0m"

  def initialize(output)
    super
    @depth    = 0
    @failures = []
    @counts   = { passed: 0, failed: 0, pending: 0 }
  end

  # Top-level describe groups cycle through distinct colors
  GROUP_COLORS = [
    "\e[34;1m",  # bold blue
    "\e[35;1m",  # bold magenta
    "\e[36;1m",  # bold cyan
    "\e[33;1m",  # bold yellow
  ].freeze

  def example_group_started(notification)
    group = notification.group
    if group.parent_groups.size <= 1
      output.puts if @depth.zero?
      color = GROUP_COLORS[@depth % GROUP_COLORS.size]
      output.puts "  #{color}#{group.description}\e[0m"
    else
      output.puts "    #{'  ' * (@depth - 1)}\e[90m▸ \e[0m\e[37m#{group.description}\e[0m"
    end
    @depth += 1
  end

  def example_group_finished(_notification)
    @depth -= 1 if @depth > 0
  end

  def example_passed(notification)
    @counts[:passed] += 1
    print_example(PASS, notification.example)
  end

  def example_failed(notification)
    @counts[:failed] += 1
    ex    = notification.example
    exc   = ex.execution_result.exception
    badge = exc.is_a?(RSpec::Expectations::ExpectationNotMetError) ? FAIL : ERROR
    print_example(badge, ex)
    @failures << notification
  end

  def example_pending(notification)
    @counts[:pending] += 1
    ex = notification.example
    output.puts "    #{'  ' * [0, @depth - 1].max}#{SKIP}  #{ex.description}"
  end

  def dump_summary(notification)
    output.puts
    output.puts DIVIDER_FAT

    unless @failures.empty?
      output.puts "\n  \e[1;31mFailures:\e[0m\n"
      @failures.each_with_index do |n, i|
        ex  = n.example
        exc = ex.execution_result.exception
        output.puts "  \e[1m#{i + 1}) #{ex.full_description}\e[0m"
        exc.message.lines.first(6).each do |line|
          output.puts "     \e[31m#{line.rstrip}\e[0m"
        end
        output.puts "     \e[90m# #{ex.location}\e[0m"
        output.puts
      end
      output.puts DIVIDER
    end

    t   = notification.examples.size
    p   = @counts[:passed]
    f   = @counts[:failed]
    s   = @counts[:pending]
    sec = format('%.3fs', notification.duration)

    parts = ["\e[32m#{p} passed\e[0m"]
    parts << "\e[31m#{f} failed\e[0m"  if f > 0
    parts << "\e[33m#{s} pending\e[0m" if s > 0

    overall = f.zero? ? "\e[32;1m✔  All #{t} tests passed\e[0m" : "\e[31;1m✖  #{f} of #{t} tests failed\e[0m"
    output.puts "\n  #{overall}"
    output.puts "  #{parts.join('  |  ')}  \e[90m(#{sec})\e[0m"
    output.puts DIVIDER_FAT
  end

  private

  def print_example(badge, example)
    indent = '  ' * [0, @depth - 1].max
    time   = format('%.3fs', example.execution_result.run_time)
    output.puts "    #{indent}#{badge}  #{example.description}  \e[90m(#{time})\e[0m"
  end
end

# ─── Helpers ──────────────────────────────────────────────────────────────────

# Set $? to a real Process::Status with the given exit code without touching
# any toolchain (spawns `/bin/sh -c "exit N"`). Kernel.system is called on the
# Kernel module so it bypasses stubs installed on the example's `self`.
def set_last_status(code)
  Kernel.system("exit #{code}")
end

# Create a fake `aws` executable in +dir+ that records its arguments and exits 0.
# Used so the subprocess never reaches the real AWS CLI or the network.
def write_fake_aws(dir)
  path = File.join(dir, 'aws')
  File.write(path, <<~SH)
    #!/bin/sh
    echo "$@" >> "#{File.join(dir, 'aws_calls.log')}"
    exit 0
  SH
  File.chmod(0o755, path)
  path
end

# Run main.rb in a subprocess with given ENV hash.
# Unset keys by passing nil as value.
def run_main(env = {})
  clean_env = {
    'AWS_ACCESS_KEY_ID'     => nil,
    'AWS_SECRET_ACCESS_KEY' => nil,
    'AWS_BUCKET_NAME'       => nil,
    'AC_INPUT_FILE_PATH'    => nil,
    'AWS_BUCKET_REGION'     => nil,
    'AWS_TARGET_DIR'        => nil,
    'AC_ENV_FILE_PATH'      => nil
  }.merge(env)
  # Keep nil values: Open3.capture3 treats a nil value as "unset this variable
  # in the child", which is what isolates the missing-variable tests from the
  # ambient environment.
  Open3.capture3(clean_env, "ruby #{MAIN_RB}")
end

# ─── Tests ────────────────────────────────────────────────────────────────────

RSpec.describe '#get_env_variable' do
  around do |example|
    old = ENV['_TEST_VAR']
    example.run
    ENV['_TEST_VAR'] = old
  end

  it 'returns the value when the key is set' do
    ENV['_TEST_VAR'] = 'hello'
    expect(get_env_variable('_TEST_VAR')).to eq('hello')
  end

  it 'returns nil when the key is missing' do
    ENV.delete('_TEST_VAR')
    expect(get_env_variable('_TEST_VAR')).to be_nil
  end

  it 'returns nil when the value is an empty string' do
    ENV['_TEST_VAR'] = ''
    expect(get_env_variable('_TEST_VAR')).to be_nil
  end

  it 'raises TypeError when the key is nil' do
    expect { get_env_variable(nil) }.to raise_error(TypeError)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#run_command' do
  before { allow($stdout).to receive(:puts) }

  it 'prints the composed command with the @@[command] prefix' do
    allow(self).to receive(:system).and_return(true)
    run_command('aws s3 cp a.txt s3://bucket/dir/')
    expect($stdout).to have_received(:puts).with('@@[command] aws s3 cp a.txt s3://bucket/dir/')
  end

  it 'passes the command string unchanged to system' do
    allow(self).to receive(:system).and_return(true)
    run_command('aws s3 cp a.txt s3://bucket/dir/ --recursive')
    expect(self).to have_received(:system).with('aws s3 cp a.txt s3://bucket/dir/ --recursive')
  end

  it 'does not exit when the command succeeds' do
    allow(self).to receive(:system).and_return(true)
    expect { run_command('aws --version') }.not_to raise_error
  end

  it 'exits with the command exit status when the command fails' do
    allow(self).to receive(:system) { set_last_status(3); false }
    expect { run_command('aws s3 cp a.txt s3://bucket/dir/') }.to raise_error(SystemExit) { |e|
      expect(e.status).to eq(3)
    }
  end

  it 'exits with the command exit status when system returns nil (command could not run)' do
    allow(self).to receive(:system) { set_last_status(127); nil }
    expect { run_command('') }.to raise_error(SystemExit) { |e|
      expect(e.status).to eq(127)
    }
  end

  it 'raises TypeError when the command is nil' do
    expect { run_command(nil) }.to raise_error(TypeError)
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#install_aws_cli' do
  let(:commands) { [] }

  before do
    allow(self).to receive(:run_command) { |cmd| commands << cmd }
  end

  context 'when the AWS CLI is already installed' do
    before { allow(self).to receive(:system).with('aws --version') { set_last_status(0); true } }

    it 'checks the installed version' do
      install_aws_cli
      expect(self).to have_received(:system).with('aws --version')
    end

    it 'does not run any install command' do
      install_aws_cli
      expect(commands).to be_empty
    end
  end

  context 'when the AWS CLI is missing' do
    before { allow(self).to receive(:system).with('aws --version') { set_last_status(127); nil } }

    context 'on macOS' do
      before { stub_const('OS', double('OS', mac?: true)) }

      it 'downloads the macOS pkg and installs it' do
        install_aws_cli
        expect(commands).to eq([
          "curl #{AWS_DOWNLOAD_URL_FOR_MACOS} -o \"AWSCLIV2.pkg\"",
          'sudo installer -pkg AWSCLIV2.pkg -target /'
        ])
      end
    end

    context 'on Linux' do
      before { stub_const('OS', double('OS', mac?: false)) }

      it 'downloads the Linux zip, unzips and installs it' do
        install_aws_cli
        expect(commands).to eq([
          "curl #{AWS_DOWNLOAD_URL_FOR_LINUX} -o \"awscliv2.zip\"",
          'unzip awscliv2.zip && ./aws/install'
        ])
      end
    end

    context 'when the download fails' do
      before do
        stub_const('OS', double('OS', mac?: false))
        allow(self).to receive(:run_command) do |cmd|
          commands << cmd
          exit 1
        end
      end

      it 'exits and does not run the install command' do
        expect { install_aws_cli }.to raise_error(SystemExit)
        expect(commands).to eq(["curl #{AWS_DOWNLOAD_URL_FOR_LINUX} -o \"awscliv2.zip\""])
      end
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe 'ENV validation' do
  let(:tmpdir)     { Dir.mktmpdir('aws_s3_env_test') }
  let(:fake_bin)   { File.join(tmpdir, 'bin').tap { |d| FileUtils.mkdir_p(d) } }
  let(:input_file) { File.join(tmpdir, 'artifact.txt').tap { |p| File.write(p, 'data') } }
  let(:env_file)   { File.join(tmpdir, 'ac_env') }
  let(:base_env) do
    write_fake_aws(fake_bin)
    {
      'PATH'                  => "#{fake_bin}#{File::PATH_SEPARATOR}#{ENV['PATH']}",
      'AWS_ACCESS_KEY_ID'     => 'test-key-id',
      'AWS_SECRET_ACCESS_KEY' => 'test-secret',
      'AWS_BUCKET_NAME'       => 'test-bucket',
      'AC_INPUT_FILE_PATH'    => input_file,
      'AWS_TARGET_DIR'        => 'builds'
    }
  end

  after { FileUtils.rm_rf(tmpdir) }

  shared_examples 'a failing AC_ENV_FILE_PATH validation' do
    it 'exits non-zero and reports AC_ENV_FILE_PATH on stderr' do
      _out, err, status = run_main(env)
      expect(status.exitstatus).not_to eq(0)
      expect(err).to match(/AC_ENV_FILE_PATH is missing or empty/)
    end
  end

  context 'AC_ENV_FILE_PATH is missing' do
    let(:env) { base_env }
    include_examples 'a failing AC_ENV_FILE_PATH validation'
  end

  context 'AC_ENV_FILE_PATH is empty string' do
    let(:env) { base_env.merge('AC_ENV_FILE_PATH' => '') }
    include_examples 'a failing AC_ENV_FILE_PATH validation'
  end

  context 'AC_ENV_FILE_PATH is set' do
    it 'exits 0 and appends AC_AWS_UPLOAD_URL to the env file' do
      _out, err, status = run_main(base_env.merge('AC_ENV_FILE_PATH' => env_file))
      expect(status.exitstatus).to eq(0), err
      expect(File.read(env_file)).to eq("AC_AWS_UPLOAD_URL=s3://test-bucket/builds/\n")
    end
  end
end

# ─── Coverage Report ──────────────────────────────────────────────────────────
def print_coverage_report
  return unless defined?(Coverage) && Coverage.running?

  result = begin
    Coverage.result(stop: false, clear: false)
  rescue ArgumentError
    Coverage.result
  end

  main_path = result.keys.find { |p| p&.end_with?('main.rb') }
  return puts("\nCoverage: main.rb not found in results") unless main_path

  data      = result[main_path]
  lines     = data.each_with_index.reject { |c, _| c.nil? }
  total     = lines.size
  covered   = lines.count { |c, _| c.to_i > 0 }
  pct       = total.positive? ? (covered * 100.0 / total).round(1) : 100.0
  uncovered = lines.select { |c, _| c.to_i == 0 }.map { |_, i| i + 1 }

  color = pct == 100 ? "\e[32;1m" : pct >= 80 ? "\e[33m" : "\e[31m"
  bar_filled = (pct / 5).round
  bar = "\e[32m" + '█' * bar_filled + "\e[90m" + '░' * (20 - bar_filled) + "\e[0m"

  puts "\n\e[90m#{'═' * 72}\e[0m"
  puts '  Coverage Report'
  puts "\e[90m#{'─' * 72}\e[0m"
  puts "  main.rb  #{bar}  #{color}#{pct}%\e[0m  (#{covered}/#{total} lines)"
  if uncovered.any? && uncovered.size <= 20
    puts "  Uncovered lines: \e[90m#{uncovered.join(', ')}\e[0m"
  elsif uncovered.any?
    puts "  Uncovered lines: \e[90m#{uncovered.first(15).join(', ')} … (+#{uncovered.size - 15} more)\e[0m"
  end
  puts "\e[90m#{'═' * 72}\e[0m"
end

# ─── Runner ───────────────────────────────────────────────────────────────────
if __FILE__ == $PROGRAM_NAME
  RSpec.configure do |config|
    config.add_formatter ReadableFormatter
    config.color        = true
    config.order        = :defined
  end

  exit_code = RSpec::Core::Runner.run(['--order', 'defined'])
  print_coverage_report
  exit exit_code
end
