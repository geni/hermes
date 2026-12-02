require 'json'

puts "Loading deploy tasks..."

namespace :deploy do

  desc 'Restart the rails servers'
  task :restart_web do
    next if my_env('no_restart') || my_env('no_restart_web')

    pid_file = "#{fetch(:deploy_to)}/run/puma.pid"

    on roles(:app) do |host|
      if test "[ -e #{pid_file} ]"
        execute :pkill, '-USR2', "--pidfile #{pid_file}"
      end
    end
  end

  after 'deploy:symlink:release', 'deploy:restart_web'

  desc 'Fetch the dashboard from each app host and dump the response'
  task :curl_web do
    next if my_env('no_curl')

    url      = "http://localhost:#{fetch(:app_port)}#{fetch(:app_path)}"
    attempts = my_env('curl_attempts', 10).to_i
    delay    = my_env('curl_delay', 3).to_i

    on roles(:app) do |host|
      nickname = host.properties.nickname || host.hostname
      body     = nil
      code     = nil

      attempts.times do |attempt|
        # The status code is appended to the body rather than taken from -i,
        # so the output we dump is the body alone. `|| true` because capture
        # raises on a non-zero exit, and a connection refused while puma is
        # still re-execing is expected here.
        raw = capture("curl -sS --max-time 30 -w '\\n%{http_code}' #{url} 2>&1 || true")
        body, _newline, code = raw.rpartition("\n")
        break if code =~ /\A[23]\d\d\z/

        sleep delay if attempt < attempts - 1
      end

      pretty = begin
                 JSON.pretty_generate(JSON.parse(body))
               rescue StandardError
                 body
               end

      if code =~ /\A[23]\d\d\z/
        info "#{nickname}: GET #{url} (#{code})\n#{pretty}"
      else
        error "#{nickname}: GET #{url} failed after #{attempts} attempts (#{code})\n#{pretty}"
      end
    end
  end

  after 'deploy:published', 'deploy:curl_web'

  before :cleanup, :send_deployment_email do
    # don't email unless we've deployed
    on primary(:app) do
      subject = "[Hermes DEPLOYED] #{fetch(:stage)} #{fetch(:branch)}"
      body = ["Deployed at: #{Time.now}", "Deployed by: #{my_env('user')} from #{Socket.gethostname}"]
      body << ''
      body << "ON SERVERS: #{my_env('hosts')}" if my_env('hosts')
      body << "Branch: #{fetch(:branch)}"
      body << 'Last commits:'
      body << ''
      body << latest_commits(10)
      body = body.join("\n")

      info 'Sending email notification...'
      send_mail(:subject => subject, :body => body)
    end
  end

end # namespace :deploy
