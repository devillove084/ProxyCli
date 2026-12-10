#!/usr/bin/ruby
require 'json'
require 'open3'
require 'tempfile'

class MihomoJob
  STAGES = {
    'refresh' => ['refresh.rb', ['--reload'], '订阅刷新或热加载失败；请查看任务日志。'],
    'update' => ['update.rb', [], '内核更新失败；请查看任务日志。'],
    'select-sg' => ['select-sg.rb', [], '自动选择新加坡线路失败；请查看任务日志。'],
    'geo' => ['geo-update.rb', [], 'GeoSite / GeoIP 更新失败；请查看任务日志。']
  }.freeze
  APPROVAL_REQUIRED = 3 # Exit status from update.rb.
  APPROVAL_MESSAGE = '内核更新等待 macOS Gatekeeper 批准；现有内核未被替换。'
  HEALTH_MESSAGE = 'Mihomo 内核健康检查失败；请查看任务日志。'

  def initialize(home)
    @home = home
    @health_state = File.join(home, '.health-state')
  end

  def run(job)
    return health if job == 'health'

    script, args, message = STAGES.fetch(job)
    system('/usr/bin/ruby', File.join(@home, script), *args)
    status = $?
    return 0 if status&.success?

    code = status&.exitstatus || (status&.signaled? ? 128 + status.termsig : 127)
    warn "ProxyCli #{job}: 子进程退出状态 #{code}。"
    notify(job, job == 'update' && code == APPROVAL_REQUIRED ? APPROVAL_MESSAGE : message)
    code
  end

  private

  def notify(job, message)
    warn "ProxyCli #{job}: 尝试发送 macOS 通知。"
    unless system('/usr/bin/osascript', '-e', %(display notification "#{message}" with title "ProxyCli"),
                  out: File::NULL, err: File::NULL)
      warn "ProxyCli #{job}: macOS 通知命令失败。"
    end
  end

  def health
    File.open(File.join(@home, '.health-lock'), File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      previous = File.exist?(@health_state) ? File.read(@health_state).chomp : nil
      pid = core_pid
      return 0 if pid && pid == previous

      failure = health_failure(pid)
      if failure
        unless previous == 'failed'
          save_health('failed')
          warn "ProxyCli health: #{failure}。"
          notify('health', HEALTH_MESSAGE)
        end
        return 1
      end

      save_health(pid)
      0
    end
  rescue SystemCallError
    warn 'ProxyCli health: 无法检查内核或存储健康状态。'
    1
  end

  def core_pid
    output, status = Open3.capture2('/bin/launchctl', 'print', "gui/#{Process.uid}/local.mihomo.core", err: File::NULL)
    output[/^[ \t]+pid = ([1-9][0-9]*)[ \t]*$/, 1] if status.success?
  end

  def health_failure(pid)
    return 'LaunchAgent 未报告内核 PID' unless pid
    return '本机 Unix 套接字版本查询失败' unless controller_ready?
    return '通过本机代理发出的 HTTPS 请求失败' unless proxy_ready?

    nil
  end

  def controller_ready?
    output, status = Open3.capture2('/usr/bin/curl', '-q', '--noproxy', '*', '--unix-socket', File.join(@home, 'mihomo.sock'),
                                   '--fail', '--silent', '--max-time', '2', 'http://localhost/version', err: File::NULL)
    return false unless status.success?

    data = JSON.parse(output)
    data.is_a?(Hash) && data['version'].is_a?(String) && !data['version'].empty?
  rescue JSON::ParserError
    false
  end

  def proxy_ready?
    system('/usr/bin/curl', '-q', '--proxy', 'http://127.0.0.1:17890', '--noproxy', '', '--proto', '=https',
           '--head', '--fail', '--silent', '--max-time', '8', 'https://api.github.com/', out: File::NULL, err: File::NULL)
  end

  def save_health(value)
    Tempfile.create('.health-', @home) do |file|
      file.puts(value)
      file.close
      File.rename(file.path, @health_state)
    end
  end
end

if $PROGRAM_NAME == __FILE__
  File.umask(0o077)
  unless ARGV.length == 1 && (ARGV.first == 'health' || MihomoJob::STAGES.key?(ARGV.first))
    abort '用法：run-job.rb refresh|update|select-sg|geo|health'
  end

  exit MihomoJob.new(File.dirname(File.realpath(__FILE__))).run(ARGV.first)
end
