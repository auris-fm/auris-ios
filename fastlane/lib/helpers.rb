# frozen_string_literal: true

TVOS_NOTE_PREFIX = '- [tvOS]'

# App Store Connect maximums, plus a budget for the English source where there is a basis for one.
# https://developer.apple.com/help/app-store-connect/reference/app-information/platform-version-information/
#
# `gp_downloadmetadata` writes nothing for a locale whose translation is over the maximum, having already
# deleted that locale's file. `deliver` fills the gap from `default/`, so the locale silently ships the
# English copy in place of its translation. The budget keeps the English source short enough for
# translations, which run longer, to fit.
#
# Budgets are field-specific: the description keeps a deliberate reserve, while keywords are already
# constrained by a committed translation at the hard maximum. Subtitles and release notes use only their
# hard maximum.
APP_STORE_METADATA_LIMITS = {
  'release_notes.txt' => { max_size: 4000 },
  'subtitle.txt' => { max_size: 30 },
  # 3400 keeps a deliberate reserve; the measured expansion alone would allow ~3950.
  'description.txt' => { max_size: 4000, budget: 3400 },
  # 95 is today's source length, not a reserve: `metadata/it/keywords.txt` already sits at 100 of 100,
  # so raising this needs the Italian translation shortened in GlotPress first.
  'keywords.txt' => { max_size: 100, budget: 95 }
}.freeze

# Use this to ensure all env vars a lane requires are set.
#
# The best place to call this is at the start of a lane, to fail early.
def require_env_vars!(*keys)
  keys.each { |key| get_required_env!(key) }
end

# Use this instead of getting values from `ENV` directly. It will throw an error if the requested value is missing.
def get_required_env!(key, env_file_path: USER_ENV_FILE_PATH)
  return ENV.fetch(key) if ENV.key?(key)

  message = "Environment variable '#{key}' is not set."

  if is_ci
    UI.user_error!(message)
  elsif File.exist?(env_file_path)
    UI.user_error!("#{message} Consider adding it to #{env_file_path}.")
  else
    env_file_example_path = 'fastlane/example.env'
    env_file_dir = File.dirname(env_file_path)
    env_file_name = File.basename(env_file_path)

    UI.user_error! <<~MSG
      #{env_file_name} not found in #{env_file_dir}!

      Please copy #{env_file_example_path} to #{env_file_path} and fill in the values for the automation you require.

      mkdir -p #{env_file_dir} && cp #{env_file_example_path} #{env_file_path}
    MSG
  end
end

# Classifies an App Store metadata file's length as `:over_max`, `:over_budget` or `:ok`.
#
# Stays free of `UI` so `fastlane/test/helpers_test.rb` can exercise it under bare Ruby, without fastlane loaded.
def app_store_metadata_length_verdict(file_name, length)
  limits = APP_STORE_METADATA_LIMITS.fetch(file_name)
  budget = limits[:budget]

  return :over_max if length > limits.fetch(:max_size)
  return :over_budget if budget && length > budget

  :ok
end

# @return [Integer] Maximum number of characters App Store Connect accepts for that metadata file
def app_store_metadata_max_size(file_name)
  APP_STORE_METADATA_LIMITS.fetch(file_name).fetch(:max_size)
end

# @return [Integer] Length of the msgid `PoFileGenerator` stores for this file, which is the length
#   `gp_downloadmetadata` later measures each translation against.
#
# `release_notes.txt` is the odd one out: it goes through `create_whats_new_entries`, which keeps the
# content and guarantees a trailing newline. The other files go through `create_standard_entry`, which
# stores `content.rstrip`.
def app_store_metadata_source_length(file_name, content)
  return content.rstrip.length unless file_name == 'release_notes.txt'

  content.end_with?("\n") ? content.length : content.length + 1
end

# Builds the iOS TestFlight changelog without tvOS-only release notes.
def ios_testflight_changelog(release_notes)
  filtered_notes = release_notes.each_line.reject { |line| line.start_with?(TVOS_NOTE_PREFIX) }.join.chomp

  filtered_notes.empty? ? +'Minor changes.' : filtered_notes
end

# Builds the tvOS TestFlight changelog from Markdown list entries marked with `[tvOS]`.
# The marker is stripped because it is selection metadata and should not be shown to testers.
def tvos_testflight_changelog(release_notes)
  filtered_notes = release_notes.each_line.filter_map do |line|
    next unless line.start_with?(TVOS_NOTE_PREFIX)

    note = line.delete_prefix(TVOS_NOTE_PREFIX).strip
    next if note.empty?

    "- #{note}"
  end.join("\n")

  filtered_notes.empty? ? +'Minor changes.' : filtered_notes
end

# Undo `setup_ci`'s keychain. Its temporary keychain is created — or, on a
# machine a previous interrupted run already leaked it onto, found — and made
# the machine's DEFAULT keychain; whatever this run leaves behind outlives it
# and breaks every later signing step there. Restore the default first (a
# deleted keychain that is still the default leaves no default at all), then
# delete the temporary keychain. The recorded "original" is trusted only when
# it is a real keychain that is not the temporary one itself: a run that
# started on an already-leaked machine must not restore the leak, and falls
# back to the login keychain instead. `after_all` and `error` cover the exits
# that run Ruby; the beta-upload step's shell guard covers the ones that do
# not (cancel, timeout, kill).
def teardown_fastlane_keychain!
  require 'shellwords'

  name = ENV['MATCH_KEYCHAIN_NAME']
  return if name.to_s.empty?

  keychain_path = File.expand_path("~/Library/Keychains/#{name}")
  # Only ever touch the keychain setup_ci itself creates. MATCH_KEYCHAIN_NAME
  # can also be set by something else (for example a Dotenv file on a local
  # run); deleting that keychain would drop a real one's certificates.
  return unless File.basename(keychain_path) == 'fastlane_tmp_keychain'
  return if keychain_path == File.expand_path('~')
  default_db = keychain_path.end_with?('-db') ? keychain_path : "#{keychain_path}-db"

  original = Fastlane::Actions.lane_context[Fastlane::Actions::SharedValues::ORIGINAL_DEFAULT_KEYCHAIN].to_s.tr('"', '').strip
  original = nil if original.empty? || original.include?(name) || !File.exist?(original.end_with?('-db') ? original : "#{original}-db")
  original ||= File.expand_path('~/Library/Keychains/login.keychain-db')

  Fastlane::Actions.sh("security default-keychain -s #{original.shellescape}", log: false) if File.exist?(original)
  # The error handler calls this too: a missing keychain (for example after
  # after_all already tore it down) must not raise from inside the handler
  # and hide the lane's real failure.
  return unless File.exist?(keychain_path) || File.exist?(default_db)
  begin
    Fastlane::Actions.sh("security delete-keychain #{keychain_path.shellescape}", log: false)
  rescue StandardError => e
    warn "could not delete the temporary keychain #{keychain_path}: #{e.message}"
  end
end
