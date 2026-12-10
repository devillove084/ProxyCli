#!/usr/bin/ruby
require 'fileutils'
require 'json'
require 'open3'
require 'shellwords'
require 'tempfile'

SOURCE = File.dirname(File.realpath(__FILE__))
HOME_DIR = Dir.home
STATE = File.join(HOME_DIR, '.config', 'mihomo')
AGENTS = File.join(HOME_DIR, 'Library', 'LaunchAgents')
CORE = File.join(HOME_DIR, '.local', 'bin', 'mihomo')

unless ARGV.empty?
  puts 'Usage: ruby install.rb  # stage scripts and user LaunchAgents; does not start them or set the system proxy'
  exit(ARGV == ['--help'] ? 0 : 1)
end

FileUtils.mkdir_p(STATE, mode: 0o700)
FileUtils.mkdir_p(AGENTS)
abort 'The Mihomo state directory must be private (chmod 700) before installation.' unless (File.stat(STATE).mode & 0o077).zero?

files = {}
%w[refresh.rb select-sg.rb update.rb geo-update.rb run-job.rb proxy.zsh].each do |file|
  files[File.join(STATE, file)] = [File.binread(File.join(SOURCE, file)), 0o600]
end

runner = ['/usr/bin/ruby', File.join(STATE, 'run-job.rb')]
jobs = {
  'core' => { 'ProgramArguments' => [CORE, '-d', STATE, '-f', File.join(STATE, 'config.yaml')],
              'RunAtLoad' => true, 'KeepAlive' => true },
  'refresh' => { 'ProgramArguments' => runner + ['refresh'],
                 'StartCalendarInterval' => { 'Day' => 1, 'Hour' => 3, 'Minute' => 15 } },
  'update' => { 'ProgramArguments' => runner + ['update'],
                'StartCalendarInterval' => { 'Day' => 1, 'Hour' => 4, 'Minute' => 0 } },
  'geo' => { 'ProgramArguments' => runner + ['geo'],
             'StartCalendarInterval' => { 'Day' => 1, 'Hour' => 5, 'Minute' => 0 } },
  'select-sg' => { 'ProgramArguments' => runner + ['select-sg'],
                   'StartCalendarInterval' => { 'Hour' => 11, 'Minute' => 0 } },
  'health' => { 'ProgramArguments' => runner + ['health'], 'StartInterval' => 300 }
}
jobs.each do |name, options|
  label = "local.mihomo.#{name}"
  data = options.merge('Label' => label, 'Umask' => 0o077,
                       'StandardOutPath' => File.join(STATE, "#{name}.stdout.log"),
                       'StandardErrorPath' => File.join(STATE, "#{name}.stderr.log"))
  xml, diagnostics, result = Open3.capture3('/usr/bin/plutil', '-convert', 'xml1', '-o', '-', '--', '-', stdin_data: JSON.generate(data))
  abort "Cannot generate #{label}: #{diagnostics.strip}" unless result.success?
  files[File.join(AGENTS, "#{label}.plist")] = [xml, 0o644]
end

files.each do |path, (content, _)|
  next unless File.exist?(path) || File.symlink?(path)
  abort "Refusing to overwrite a differing file: #{path}" if File.symlink?(path) || !File.file?(path) || File.binread(path) != content
end
files.each do |path, (content, mode)|
  next if File.exist?(path)
  Tempfile.create('.proxycli-', File.dirname(path)) do |file|
    file.binmode
    file.write(content)
    file.flush
    file.chmod(mode)
    File.rename(file.path, path)
  end
end

puts 'Scripts and LaunchAgents installed, not loaded.'
puts "Provide an approved Mihomo binary at #{CORE}, private subscription.url, GeoSite.dat, and Country.mmdb in #{STATE}."
puts "For first configuration: #{Shellwords.join(['/usr/bin/ruby', File.join(STATE, 'refresh.rb')])}"
jobs.each_key do |name|
  puts "launchctl bootstrap gui/$(id -u) #{Shellwords.escape(File.join(AGENTS, "local.mihomo.#{name}.plist"))}"
end
