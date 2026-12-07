require 'yaml'
require 'json'

def read_config(path)
  raise 'File vượt quá giới hạn 2 MB.' if File.size(path) > 2_000_000
  data = YAML.safe_load(File.read(path), [], [], false)
  raise 'Kubeconfig cần có danh sách clusters và contexts.' unless data.is_a?(Hash) && data['contexts'].is_a?(Array) && data['clusters'].is_a?(Array)
  data
end

if ARGV[0] == 'scan'
  STDOUT.sync = true
  root = File.expand_path(ARGV[1])
  abort 'Invalid directory' unless File.directory?(root) && File.readable?(root)
  max_depth = Integer(ARGV[2] || '3')
  checked = 0
  skipped = 0
  found = 0
  last_progress = 0.0
  emit = lambda { |event| puts JSON.generate(event) }
  progress = lambda do |path, force = false|
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    if force || now - last_progress >= 0.15
      emit.call(type: 'progress', checked: checked, skipped: skipped, found: found, path: path)
      last_progress = now
    end
  end
  excluded = %w[node_modules Library Applications vendor Pods .git .cache .npm .gradle]
  binary_extensions = %w[.png .jpg .jpeg .gif .webp .pdf .zip .gz .tar .dmg .mp4 .mp3 .mov .sqlite .db .woff .woff2 .ttf .icns .o .a .dylib .class .jar .pyc]
  queue = [[root, 0]]
  cursor = 0
  while cursor < queue.length
    directory, depth = queue[cursor]
    cursor += 1
    begin
      entries = Dir.children(directory).sort_by { |name| [name.match?(/kube|config|\.ya?ml$/i) ? 0 : 1, name] }
    rescue SystemCallError
      skipped += 1
      next
    end
    entries.each do |name|
      path = File.join(directory, name)
      progress.call(path)
      begin
        stat = File.lstat(path)
        if stat.symlink?
          skipped += 1
        elsif stat.directory?
          if (max_depth < 0 || depth < max_depth) && !excluded.include?(name) && (!name.start_with?('.') || name == '.kube')
            queue << [path, depth + 1]
          else
            skipped += 1
          end
        elsif stat.file?
          checked += 1
          if stat.size > 2_000_000 || binary_extensions.include?(File.extname(name).downcase) || name.include?('.kubeswitch-backup-')
            skipped += 1
            next
          end
          text = File.binread(path, 2_000_001)
          next if text.bytesize > 2_000_000
          next if text.include?("\x00") || !text.include?('contexts:') || !text.include?('clusters:')
          data = YAML.safe_load(text, [], [], false)
          next unless data.is_a?(Hash) && data['contexts'].is_a?(Array) && data['clusters'].is_a?(Array)
          contexts = data['contexts'].map { |c| c.is_a?(Hash) && c['name'].is_a?(String) ? c['name'] : nil }.compact
          next if contexts.empty?
          found += 1
          current = data['current-context'].is_a?(String) ? data['current-context'] : nil
          emit.call(type: 'config', config: {path: path, contexts: contexts, current: current})
        end
      rescue StandardError
        skipped += 1
      end
    end
  end
  progress.call(root, true)
  emit.call(type: 'done', checked: checked, skipped: skipped, found: found)
elsif ARGV[0] == 'build'
  begin
  path, context = ARGV[1], ARGV[2]
  data = read_config(path)
  raise 'Context đã chọn không còn trong file. Hãy quét lại.' unless data['contexts'].any? { |c| c.is_a?(Hash) && c['name'] == context }
  base = File.dirname(path)
  (data['clusters'] || []).each do |entry|
    next unless entry.is_a?(Hash)
    cluster = entry['cluster'] || {}
    raise 'Trường cluster phải là một mapping YAML.' unless cluster.is_a?(Hash)
    value = cluster['certificate-authority']
    cluster['certificate-authority'] = File.expand_path(value, base) if value.is_a?(String) && !value.empty?
  end
  users = data['users'] || []
  raise 'Trường users phải là danh sách YAML.' unless users.is_a?(Array)
  users.each do |entry|
    next unless entry.is_a?(Hash)
    user = entry['user'] || {}
    raise 'Trường user phải là một mapping YAML.' unless user.is_a?(Hash)
    ['client-certificate', 'client-key', 'tokenFile'].each do |key|
      value = user[key]
      user[key] = File.expand_path(value, base) if value.is_a?(String) && !value.empty?
    end
    exec = user['exec']
    # Some kubeconfig generators write exec as an empty scalar when unused.
    if exec.nil? || exec == ''
      user.delete('exec')
      exec = nil
    end
    raise 'Trường users.user.exec phải là mapping YAML có command.' if exec && !exec.is_a?(Hash)
    command = exec && exec['command']
    if command.is_a?(String) && command.include?('/') && !command.start_with?('/')
      user['exec']['command'] = File.expand_path(command, base)
    end
  end
  data['current-context'] = context
  puts YAML.dump(data)
  rescue Errno::ENOENT
    STDERR.puts 'File kubeconfig không còn tồn tại. Hãy chọn lại thư mục và quét lại.'
    exit 1
  rescue Errno::EACCES, Errno::EPERM
    STDERR.puts 'macOS từ chối đọc file kubeconfig. Chọn lại thư mục bằng nút Chọn thư mục… và kiểm tra quyền đọc của file.'
    exit 1
  rescue Psych::SyntaxError => error
    STDERR.puts "YAML không hợp lệ ở dòng #{error.line}, cột #{error.column}."
    exit 1
  rescue Psych::Exception
    STDERR.puts 'YAML có alias hoặc kiểu dữ liệu chưa được hỗ trợ. Hãy xuất kubeconfig dạng YAML thuần.'
    exit 1
  rescue StandardError => error
    messages = ['File vượt', 'Kubeconfig cần', 'Context đã', 'Trường ']
    STDERR.puts(messages.any? { |prefix| error.message.start_with?(prefix) } ? error.message : "Không xử lý được cấu hình (#{error.class}).")
    exit 1
  end
end
