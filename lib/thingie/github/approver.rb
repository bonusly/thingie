# frozen_string_literal: true

require 'octokit'
require_relative 'commenter' # SEVERITY_BY_LABEL is built from Commenter::SEVERITY_LABELS at load time
require_relative 'graphql_client'
require_relative 'linked_runs'

module Thingie
  module GitHub
    # Optionally approves a pull request when a configurable set of safety rules
    # all pass. Runs after Commenter#post_review and is disabled unless
    # approve.enabled is set in config. Reads happen on the main token; the
    # approval (and any dismissal) is attempted with the main token first, then
    # falls back to the resolve-token user (PAT) when that attempt errors.
    class Approver # rubocop:disable Metrics/ClassLength
      APPROVAL_MARKER = '<!-- thingie-approval -->'
      # Marks the single upsert-able comment that explains why a PR was not
      # auto-approved, so re-runs update it in place instead of stacking comments.
      STATUS_MARKER = '<!-- thingie-approval-status -->'
      # Never auto-approve a PR that edits Thingie's own config — that's how
      # someone would weaken the approval rules to wave their change through.
      CONFIG_PATH = '.thingie/config.toml'
      # The login Copilot code review submits its reviews as. Logins ending in [bot] are reserved
      # for GitHub Apps, so no user account can post as it.
      COPILOT_LOGIN = 'copilot-pull-request-reviewer[bot]'
      COPILOT_POLL_SECONDS = 30
      DEFAULT_COPILOT_WAIT_MINUTES = 5
      DEFAULT_MAX_CHANGES = 500
      DEFAULT_MAX_SEVERITY = 3
      DEFAULT_SKIP_LABEL = 'thingie-skip-approve'
      PROTECTED_PATH_FLAGS = File::FNM_PATHNAME | File::FNM_EXTGLOB | File::FNM_DOTMATCH
      # The most of the risk summary that is shown, cut at a sentence end. About four lines on GitHub.
      RISK_SUMMARY_LIMIT = 600

      # Inverse of Commenter::SEVERITY_LABELS, to read a thread's severity back
      # out of the comment body Thingie wrote (e.g. "[Critical]").
      SEVERITY_BY_LABEL = Commenter::SEVERITY_LABELS.invert.freeze

      Decision = Struct.new(:action, :reasons)

      # Builds an approver for a single pull request.
      #
      # @param token [String] the main GitHub token used for reads and the first approval attempt
      # @param owner [String] the repository owner
      # @param repo [String] the repository name
      # @param pr_number [Integer] the pull request number
      # @param config [Hash] the `approve` section of the resolved configuration
      # @param resolve_token [String, nil] optional PAT used as a fallback for actions the
      #   main token can't perform (e.g. team membership reads, dismissals)
      # @param llm_client [Thingie::LlmClient, nil] optional client used only for the
      #   informational risk assessment in the approval comment
      # @param review_summary [String, nil] the review's summary text, included in the risk prompt
      # @param sleeper [#call] waits the given number of seconds between checks for Copilot's review
      def initialize(token:, owner:, repo:, pr_number:, config: {}, resolve_token: nil,
                     llm_client: nil, review_summary: nil, sleeper: Kernel.method(:sleep))
        # Reads and the first approval attempt use the main token; the PAT is the
        # fallback when that attempt errors. An empty env var is treated as unset.
        resolve_token = nil if resolve_token.to_s.strip.empty?
        @client = Octokit::Client.new(access_token: token, auto_paginate: true)
        @resolve_client = resolve_token && Octokit::Client.new(access_token: resolve_token, auto_paginate: true)
        @owner = owner
        @repo = repo
        @pr_number = pr_number
        @config = config || {}
        # Optional: used only to add an informational risk assessment to the
        # approval comment. Absent client/summary just omits that section.
        @llm_client = llm_client
        @review_summary = review_summary.to_s
        @sleeper = sleeper
      end

      # Dismiss all existing Thingie approvals on this PR before a new review
      # begins, so a stale approval from a prior run never outlives the review
      # that produced it. The new run will re-approve if the rules still pass.
      # Never raises: a dismissal failure must not block the review.
      #
      # @return [void]
      def dismiss_existing_approvals
        return if dry_run?

        dismiss(thingie_approvals)
      rescue StandardError => e
        warn "Could not dismiss existing approvals — #{e.message}"
      end

      # Evaluate the rules and approve / dismiss accordingly. Never raises into
      # the run: a failure here must not fail the review that already posted.
      # Returns the Decision so the caller can emit it as a stats event; nil
      # when an error short-circuited the evaluation.
      #
      # @param report [Thingie::Report] the completed review report
      # @return [Thingie::GitHub::Approver::Decision, nil] the decision, or nil on failure
      def run(report)
        pr = @client.pull_request(slug, @pr_number)
        decision = decide(pr, report)
        log(decision)
        apply(pr, decision, report)
        sync_status_comment(pr, decision, report)
        decision
      rescue StandardError => e
        warn "Auto-approval skipped — #{e.message}"
        nil
      end

      private

      def slug
        "#{@owner}/#{@repo}"
      end

      def max_changes
        @config.fetch('max_changes', DEFAULT_MAX_CHANGES)
      end

      def max_severity
        @config.fetch('max_severity', DEFAULT_MAX_SEVERITY)
      end

      def skip_label
        @config.fetch('skip_label', DEFAULT_SKIP_LABEL)
      end

      def dry_run?
        @config['dry_run'] ? true : false
      end

      # "org/team-slug" the PR author must belong to for auto-approval. Blank
      # disables team gating.
      def approval_team
        @config['approval_team'].to_s.strip
      end

      # Bot logins (e.g. "loop-de-loops[bot]") eligible alongside approval_team
      # members: a GitHub App can't join a team, so it's named here instead.
      def approval_bots
        Array(@config['approval_bots']).map { |login| login.to_s.strip }.reject(&:empty?)
      end

      # Skip (leave existing approvals alone) for intentional non-approvals;
      # block (dismiss any stale approval) when a rule fails.
      def decide(pr, report)
        return skip("skip label '#{skip_label}' present") if labelled_skip?(pr)
        return skip('PR is a draft') if pr.draft
        return skip('the PR head moved since this review') if head_moved?(pr, report)
        return skip('approving identity is the PR author') if self_approval?(pr)
        return skip("PR author is not in the #{approval_team} team") if outside_approval_team?(pr)

        reasons = block_reasons(pr, report)
        reasons.empty? ? approve : blocked(reasons)
      end

      def block_reasons(pr, report)
        threads = thingie_threads
        reasons = []
        reasons << copilot_reason(pr) if require_copilot_approval?
        reasons << "#{CONFIG_PATH} was changed in this PR" if config_changed?
        reasons << 'a protected path was changed in this PR' if protected_path_changed?
        reasons << change_size_reason(pr) if too_many_changes?(pr)
        reasons << 'new findings at or above the approval severity threshold' if current_issues?(report)
        reasons << obfuscation_reason(report) if obfuscated?(report)
        reasons << 'open Thingie findings have no reply' if unanswered?(threads)
        reasons << 'Thingie findings were self-resolved without a reply' if self_resolved?(threads, pr)
        reasons << 'a human reviewer requested changes' if human_requested_changes?
        reasons << incomplete_reason(report) if report.unreviewed_files.any?
        reasons.concat(off_main_runs(pr))
        reasons.compact!
        reasons
      end

      def require_copilot_approval?
        @config['require_copilot_approval'] ? true : false
      end

      def copilot_wait_seconds
        @config.fetch('copilot_wait_minutes', DEFAULT_COPILOT_WAIT_MINUTES) * 60
      end

      # Copilot reviews alongside Thingie, and its finished review doesn't reliably start a run of
      # its own, so Thingie waits for it here. "Changes recommended" is a COMMENTED review, so only
      # an APPROVED review of the head commit passes.
      def copilot_reason(pr)
        sha = pr.head.sha
        review = copilot_review_of(sha)
        return "Copilot didn't review #{sha[0, 7]} within #{copilot_wait_seconds / 60} min" if review.nil?
        return if review.state == 'APPROVED'

        "Copilot did not recommend approval (its review is #{review.state.downcase.tr('_', ' ')})"
      end

      # Copilot's latest review of the commit, checked every COPILOT_POLL_SECONDS until
      # copilot_wait_minutes pass. A review Copilot dismissed on push is reported against the new
      # head too, so dismissed reviews don't count.
      def copilot_review_of(sha)
        waited = 0
        loop do
          review = @client.pull_request_reviews(slug, @pr_number).reverse.find do |candidate|
            copilot?(candidate) && candidate.commit_id == sha && candidate.state != 'DISMISSED'
          end
          return review if review || waited >= copilot_wait_seconds

          @sleeper.call(COPILOT_POLL_SECONDS)
          waited += COPILOT_POLL_SECONDS
        end
      end

      def copilot?(review)
        review.user&.login == COPILOT_LOGIN && review.user&.type == 'Bot'
      end

      # "owner/name" repositories whose Actions runs, linked from the PR, must have run from
      # that repository's default branch.
      def main_branch_run_repos
        Array(@config['main_branch_run_repos']).map(&:to_s).reject(&:empty?)
      end

      def off_main_runs(pr)
        linked_runs(pr)&.off_branch.to_a
      end

      # Only the description and the author's comments count: fixit's summary comment, which links
      # the run that opened the PR, is the author's, and a reviewer citing a test run of their own
      # shouldn't block. A run that can't be read doesn't block; the approval says it wasn't checked.
      def linked_runs(pr)
        return if main_branch_run_repos.empty?

        @linked_runs ||= begin
          texts, unread = linked_run_texts(pr)
          result = LinkedRuns.new(clients: [@client, @resolve_client].compact, repos: main_branch_run_repos)
                             .check(texts)
          result.unchecked.unshift(unread) if unread
          result
        end
      end

      def linked_run_texts(pr)
        comments = @client.issue_comments(slug, @pr_number).select { |comment| comment.user&.login == pr.user&.login }
        [[pr.body, *comments.map(&:body)], nil]
      rescue Octokit::Error, Faraday::Error => e
        warn "Could not read PR comments for linked runs — #{e.message}"
        [[pr.body], 'runs linked from PR comments (comments could not be read)']
      end

      # An approval must not stand on a review that skipped part of the change.
      def incomplete_reason(report)
        files = report.unreviewed_files.uniq
        shown = files.first(3)
        shown << '...' if files.size > shown.size
        "#{files.size} file(s) got no review (#{shown.join(', ')})"
      end

      # Obfuscation findings are a hard block regardless of [approve] max_severity:
      # encoded or dynamically-constructed code must always get human review, the
      # same fail-safe posture as config/protected-path changes. Catches both
      # scanner findings from this run and LLM findings that carried the tag.
      def obfuscated?(report)
        report.issues.any? { |issue| issue.tags.to_a.include?('obfuscation') }
      end

      def obfuscation_reason(report)
        files = report.issues
                      .select { |issue| issue.tags.to_a.include?('obfuscation') }
                      .map(&:file).uniq
        "obfuscated code detected in #{files.join(', ')}"
      end

      def approve
        Decision.new(:approve, [])
      end

      def blocked(reasons)
        Decision.new(:block, reasons)
      end

      def skip(reason)
        Decision.new(:skip, Array(reason))
      end

      def labelled_skip?(pr)
        Array(pr.labels).any? { |label| label_name(label) == skip_label }
      end

      def label_name(label)
        label.respond_to?(:name) ? label.name : label['name']
      end

      def self_approval?(pr)
        me = approving_login
        !me.nil? && pr.user&.login == me
      end

      # True when team gating is configured and the PR author is not an active
      # member. Skips (not blocks) so a human's existing approval is left intact.
      def outside_approval_team?(pr)
        return false if approval_team.empty?

        !approval_bot?(pr) && !author_on_approval_team?(pr)
      end

      def approval_bot?(pr)
        approval_bots.include?(pr.user&.login)
      end

      def author_on_approval_team?(pr)
        login = pr.user&.login
        org, team_slug = approval_team.split('/', 2)
        return false if login.nil? || org.to_s.empty? || team_slug.to_s.empty?

        team_membership_active?(org, team_slug, login)
      end

      # Reading org team membership needs read:org, which the Actions
      # GITHUB_TOKEN usually lacks — try the resolve-token PAT first, then the
      # main token. A 404 is a definitive "not a member"; any other error leaves
      # membership undetermined, which fails safe (treated as not eligible).
      def team_membership_active?(org, team_slug, login)
        path = "/orgs/#{org}/teams/#{team_slug}/memberships/#{login}"
        [@resolve_client, @client].compact.each do |client|
          return client.get(path)[:state] == 'active'
        rescue Octokit::NotFound
          return false
        rescue Octokit::Error
          next
        end
        false
      end

      # Tokens that can't read /user (Actions GITHUB_TOKEN, App installation
      # tokens) leave the identity unknown; the GitHub 422 on the approve call is
      # the backstop in that case.
      def approving_login
        @client.user.login
      rescue Octokit::Error
        nil
      end

      def config_changed?
        changed_files.include?(CONFIG_PATH)
      end

      # Block when any changed file matches a configured protected glob (e.g.
      # billing code, sensitive config). Unlike exclude_files, `**/*` here also
      # matches hidden files, so `.agents/**/*` covers `.agents/x/.manifest.json`.
      def protected_path_changed?
        patterns = Array(@config['protected_paths'])
        changed_files.any? { |file| path_matches?(file, patterns) }
      end

      # As in .gitignore, the last pattern that matches decides, and a leading `!`
      # carves files back out: `["config/**/*", "!config/locales/**/*",
      # "config/locales/secure/**/*"]` matches config/ but its locales, except secure/.
      def path_matches?(file, patterns)
        patterns.reverse_each do |pattern|
          negated = pattern.start_with?('!')
          return !negated if File.fnmatch?(pattern.delete_prefix('!'), file, PROTECTED_PATH_FLAGS)
        end
        false
      end

      # A rename counts as both paths, so moving a protected file out of a
      # protected directory still needs a human.
      def changed_files
        @changed_files ||= pr_files.flat_map { |file| [file.filename, file.previous_filename] }.compact
      end

      def pr_files
        @pr_files ||= @client.pull_request_files(slug, @pr_number)
      end

      # A newer push gets its own review; approving it with this one's report
      # would approve code nobody reviewed.
      def head_moved?(pr, report)
        reviewed = report.target.commit_sha.to_s
        !reviewed.empty? && reviewed != pr.head.sha
      end

      # Fail safe: an unknown size (nil) blocks approval so a PR whose size
      # GitHub doesn't report still requires a human, rather than bypassing the
      # ceiling.
      def too_many_changes?(pr)
        count = change_count(pr)
        count.nil? || count > max_changes
      end

      def change_size_reason(pr)
        count = change_count(pr)
        return 'PR change size is unknown' if count.nil?

        "PR has #{count} changes (max #{max_changes})"
      end

      # nil when GitHub doesn't report the size. Lines in files matching
      # max_changes_exclude (e.g. specs, locale yml) are taken off the total; if
      # GitHub's file list is cut short, less is taken off, so the count only errs high.
      def change_count(pr)
        additions = pr.additions
        deletions = pr.deletions
        return nil if additions.nil? || deletions.nil?

        additions + deletions - excluded_change_count
      end

      def excluded_change_count
        patterns = Array(@config['max_changes_exclude'])
        return 0 if patterns.empty?

        pr_files.select { |file| path_matches?(file.filename, patterns) }
                .sum { |file| file.additions.to_i + file.deletions.to_i }
      end

      def current_issues?(report)
        report.issues.any? { |issue| qualifying?(issue.severity) }
      end

      # An open finding counts as acknowledged once someone replies saying it's fixed or skipped.
      def unanswered?(threads)
        threads.any? { |thread| !thread['isResolved'] && qualifying?(thread_severity(thread)) && !reply_on(thread) }
      end

      # Every qualifying Thingie thread that's resolved must have been resolved by
      # someone who is neither the PR author nor a contributor, or carry a reply
      # saying why. Unknown resolver (e.g. deleted account) fails safe.
      def self_resolved?(threads, pr)
        insiders = insider_logins(pr)
        threads.any? do |thread|
          next false unless thread['isResolved'] && qualifying?(thread_severity(thread))
          next false if reply_on(thread)

          resolver = thread.dig('resolvedBy', 'login')
          resolver.nil? || insiders.include?(resolver)
        end
      end

      # The latest comment in the thread that isn't Thingie's own, or nil.
      def reply_on(thread)
        finding, *replies = thread.dig('comments', 'nodes').to_a
        thingie = finding&.dig('author', 'login')
        replies.reverse.find do |comment|
          !comment['body'].to_s.include?(Commenter::REVIEW_COMMENT_MARKER) && comment.dig('author', 'login') != thingie
        end
      end

      # PR author plus everyone who authored or committed code in the PR. Does
      # not cover Co-authored-by trailers (not real commit identities).
      def insider_logins(pr)
        logins = [pr.user&.login]
        @client.pull_request_commits(slug, @pr_number).each do |commit|
          logins << commit.author&.login
          logins << commit.committer&.login
        end
        logins.compact.uniq
      end

      # Treat unknown severity as qualifying so an unparseable thread fails safe.
      # For findings from this run, `report.issues` already reflects any critic
      # severity override (Verifier#call applies it before the report is built),
      # so a downgrade automatically stops blocking approval with no extra
      # plumbing here — this method never sees the pre-critic grade.
      def qualifying?(severity)
        severity.nil? || severity <= max_severity
      end

      def thingie_threads
        @thingie_threads ||= GraphqlClient.new(@client)
                                          .review_threads(owner: @owner, repo: @repo, pr_number: @pr_number)
                                          .select { |thread| thingie_thread?(thread) }
      end

      def thingie_thread?(thread)
        thread.dig('comments', 'nodes', 0, 'body').to_s.include?(Commenter::REVIEW_COMMENT_MARKER)
      end

      def thread_severity(thread)
        body = thread.dig('comments', 'nodes', 0, 'body').to_s
        label = body[/\[([A-Za-z]+)\]/, 1]
        SEVERITY_BY_LABEL[label]
      end

      def apply(pr, decision, report)
        return if dry_run?

        case decision.action
        when :approve
          # Drop any approval left over from an earlier commit before approving
          # the current head, so an approval never outlives the exact commit it
          # was granted for.
          dismiss(superseded_approvals(pr.head.sha))
          ensure_approved(pr, report)
        when :block
          dismiss(thingie_approvals)
        end
      end

      def ensure_approved(pr, report)
        return if approved_for?(pr.head.sha)

        # Main token first, PAT fallback. The PAT fallback covers the common
        # case where the main token (GITHUB_TOKEN) lacks approval rights.
        attempt_with_fallback('approve PR') do |client|
          client.create_pull_request_review(slug, @pr_number, event: 'APPROVE', commit_id: pr.head.sha,
                                                              body: approval_body(pr, report))
        end
      end

      def approval_body(pr, report)
        [APPROVAL_MARKER, *approval_details(pr, report)].compact.join("\n\n")
      end

      def dry_run_approval_body(pr, report)
        [
          STATUS_MARKER,
          '_Dry run — no approval action was taken._',
          'Thingie would automatically approve this PR: all auto-approval rules passed.',
          *approval_details(pr, report)
        ].compact.join("\n\n")
      end

      # The risk read is the part a person reads, so it comes first and stays short; the rule and check
      # lists are there for the record and fold away under Thingie details.
      def approval_details(pr, report)
        [risk_assessment_section(pr, report), answered_section, details_section(report, pr)]
      end

      # Findings answered with a reply, so a person can read each answer before merging.
      def answered_section
        lines = thingie_threads.filter_map do |thread|
          next unless qualifying?(thread_severity(thread))

          reply = reply_on(thread)
          "#{finding_title(thread)}: [#{reply.dig('author', 'login')}'s reply](#{reply['url']})" if reply
        end
        listed('Findings answered with a reply', lines) if lines.any?
      end

      def finding_title(thread)
        body = thread.dig('comments', 'nodes', 0, 'body').to_s
        body[/\*\*(\[[A-Za-z]+\][^*]*)\*\*/, 1] || thread['path'].to_s
      end

      def listed(title, lines)
        "**#{title}**\n#{lines.map { |line| "- #{line}" }.join("\n")}"
      end

      # Deterministic list of the gates that were satisfied for this approval.
      def passed_rules_section(pr)
        checks = ['No Thingie config change', 'No protected paths changed']
        checks.unshift('Copilot approved the current commit') if require_copilot_approval?
        checks << change_size_check(pr)
        checks << "No findings at or above #{severity_label(max_severity)} (#{max_severity})"
        checks << 'Every open Thingie finding has a reply'
        checks << 'No findings resolved by the PR author or a contributor without a reply'
        checks << 'No human reviewer requested changes'
        checks << 'Every file was reviewed'
        checks << 'No linked workflow run came from off the default branch' if linked_runs(pr)&.unchecked&.empty?
        checks << author_check(pr) unless approval_team.empty?
        listed('Checks passed', checks)
      end

      def severity_label(severity)
        Commenter::SEVERITY_LABELS.fetch(severity, "severity #{severity}")
      end

      # Other required checks Thingie does not evaluate (e.g. a security pass, the
      # test suite) that still gate merge. Configured via approve.external_checks
      # so a repo can make clear that Thingie's approval isn't the only gate.
      def external_checks_section
        checks = Array(@config['external_checks']).map(&:to_s).reject(&:empty?)
        return nil if checks.empty?

        listed('Checks not evaluated', checks)
      end

      def author_check(pr)
        return "Author #{pr.user.login} is an approved bot" if approval_bot?(pr)

        "Author is a member of #{approval_team}"
      end

      # Linked runs Thingie couldn't read, so a reader knows that check didn't cover them.
      def unchecked_runs_section(pr)
        unchecked = linked_runs(pr)&.unchecked.to_a
        return nil if unchecked.empty?

        listed('Linked runs not checked (no token could read them)', unchecked)
      end

      def change_size_check(pr)
        count = change_count(pr)
        count.nil? ? 'Change size within limit' : "Change size within limit (#{count} of max #{max_changes})"
      end

      # Informational only: an LLM risk level + summary. Omitted when no LLM
      # client is configured or the call fails — it must never block an approval
      # the deterministic rules already granted.
      def risk_assessment_section(pr, report)
        return nil unless @llm_client

        content = risk_assessment(pr, report)
        return nil if content.nil?

        level = content['risk_level'] || content[:risk_level]
        summary = content['summary'] || content[:summary]
        return nil if level.to_s.strip.empty? || summary.to_s.strip.empty?

        "**Risk assessment: #{level}**\n\n#{clip(summary.to_s.strip)}"
      rescue StandardError => e
        warn "Risk assessment skipped — #{e.message}"
        nil
      end

      # Cuts a long summary at the last sentence end before the limit.
      def clip(text)
        return text if text.length <= RISK_SUMMARY_LIMIT

        head = text[0, RISK_SUMMARY_LIMIT]
        stop = head.rindex(/[.!?](\s|\z)/)
        stop ? head[0..stop] : head
      end

      def risk_assessment(pr, report)
        response = @llm_client.complete_with_schema(risk_prompt(pr, report), Schemas::RISK_ASSESSMENT_SCHEMA)
        content = response&.content
        content = JSON.parse(content) if content.is_a?(String)
        content if content.is_a?(Hash)
      end

      def risk_prompt(pr, _report)
        <<~PROMPT
          A pull request has already passed all of Thingie's automated approval rules,
          so do NOT restate or list those rules. Instead, look at the actual code change
          below and give an honest assessment of the real-world risk of merging it,
          focused on: regressions in existing behavior, downtime or availability impact,
          and whether it removes or weakens any security controls.

          Pull request: #{pr.title}

          Code changes (diff):
          #{pr_diff[0, 12_000]}

          Review summary for context:
          #{@review_summary[0, 3000]}

          Auto-approval is appropriate for Low or Medium risk. Return risk_level of "Low"
          or "Medium" and a reason of two to four sentences, under 90 words, that justifies
          the approval, grounded in the code change (call out any regression, downtime, or
          security concern you do see, even if you still rate it Medium).
        PROMPT
      end

      # Unified diff of the PR's changed files, for the risk assessment. Best
      # effort: an API failure just yields an empty diff (risk section still runs
      # on the summary, or is omitted if that also fails).
      def pr_diff
        @client.pull_request_files(slug, @pr_number).filter_map do |file|
          next unless file.patch

          "--- #{file.filename}\n#{file.patch}"
        end.join("\n\n")
      rescue Octokit::Error
        ''
      end

      def details_section(report, pr)
        rows = ["- Thingie version: #{Thingie::VERSION}"]
        rows << "- Review model: #{report.model}" unless report.model.to_s.strip.empty?
        scored_by = decision_model(report)
        rows << "- Decision model: #{scored_by}" if scored_by
        parts = [rows.join("\n"), passed_rules_section(pr), unchecked_runs_section(pr), external_checks_section].compact
        "<details><summary>Thingie details</summary>\n\n#{parts.join("\n\n")}\n\n</details>"
      end

      def version_line(report)
        parts = ["Thingie v#{Thingie::VERSION}"]
        model = report.model.to_s.strip
        parts << model unless model.empty?
        scored_by = decision_model(report)
        parts << "decision model: #{scored_by}" if scored_by
        "_#{parts.join(' · ')}_"
      end

      # The System One model that scored the change, or nil when it wasn't scored.
      def decision_model(report)
        model = report.change_risk&.dig('model').to_s.strip
        model unless model.empty?
      end

      # Prior Thingie approvals granted for a commit other than the current head.
      # A new push supersedes them, so they must not keep counting.
      def superseded_approvals(head_sha)
        thingie_approvals.reject { |review| review.commit_id == head_sha }
      end

      def dismiss(reviews)
        reviews.each do |review|
          attempt_with_fallback("dismiss stale approval ##{review.id}") do |client|
            client.dismiss_pull_request_review(slug, @pr_number, review.id,
                                               'Thingie auto-approval no longer applies.')
          end
        end
      end

      # Try each write client in order; return on the first success. If they all
      # fail, warn with the last error rather than failing the run.
      def attempt_with_fallback(action)
        last_error = nil
        [@client, @resolve_client].compact.each do |client|
          return yield(client)
        rescue Octokit::Error => e
          last_error = e
        end
        warn "Could not #{action} — #{last_error&.message}"
      end

      def approved_for?(sha)
        thingie_approvals.any? { |review| review.commit_id == sha }
      end

      def thingie_approvals
        @client.pull_request_reviews(slug, @pr_number).select do |review|
          review.state == 'APPROVED' && review.body.to_s.include?(APPROVAL_MARKER)
        end
      end

      # Block when a human reviewer's current review is CHANGES_REQUESTED — a
      # human's active pushback must never be waved through. Undeterminable state
      # fails safe (block), consistent with the other fail-safe gates.
      def human_requested_changes?
        latest_human_review_states.value?('CHANGES_REQUESTED')
      rescue Octokit::Error
        true
      end

      # Each human reviewer's most recent approval-affecting review state, so a
      # later approval or dismissal supersedes an earlier CHANGES_REQUESTED.
      # Thingie's own reviews (APPROVAL_MARKER) are ignored; COMMENTED/PENDING
      # reviews don't change a reviewer's state and are skipped.
      def latest_human_review_states
        @client.pull_request_reviews(slug, @pr_number).each_with_object({}) do |review, states|
          next if review.body.to_s.include?(APPROVAL_MARKER)
          next unless %w[APPROVED CHANGES_REQUESTED DISMISSED].include?(review.state)

          login = review.user&.login
          states[login] = review.state unless login.nil?
        end
      end

      def log(decision)
        prefix = dry_run? ? '[dry-run] ' : ''
        if decision.action == :approve
          warn "#{prefix}Thingie auto-approval: approving PR ##{@pr_number}."
        else
          warn "#{prefix}Thingie auto-approval: #{decision.action} — #{decision.reasons.join('; ')}."
        end
      end

      # Surface the decision on the PR itself, not just in the workflow log.
      # Blocked or skipped decisions upsert a single status comment explaining
      # why. A real approval removes any stale comment; a dry-run approval
      # instead posts the approval details without taking approval action.
      # Never raises into the run.
      def sync_status_comment(pr, decision, report)
        existing = status_comment
        if decision.action == :approve && dry_run?
          upsert_status_comment(existing, dry_run_approval_body(pr, report))
        elsif decision.action == :approve
          remove_status_comment(existing) if existing
        else
          upsert_status_comment(existing, status_body(decision, report))
        end
      rescue Octokit::Error => e
        warn "Could not post auto-approval status comment — #{e.message}"
      end

      def status_comment
        @client.issue_comments(slug, @pr_number).find { |comment| comment.body.to_s.include?(STATUS_MARKER) }
      end

      def status_body(decision, report)
        blocked = decision.action == :block
        headline = blocked ? 'Thingie did not auto-approve this PR:' : 'Thingie auto-approval skipped:'
        reasons = decision.reasons.map { |reason| "- #{reason}" }.join("\n")
        parts = [STATUS_MARKER]
        parts << '_Dry run — no approval action was taken._' if dry_run?
        parts << "**#{headline}**"
        parts << reasons
        parts << version_line(report)
        parts.join("\n\n")
      end

      def upsert_status_comment(existing, body)
        if existing
          attempt_with_fallback("update approval status comment ##{existing.id}") do |client|
            client.update_comment(slug, existing.id, body)
          end
        else
          attempt_with_fallback('post approval status comment') do |client|
            client.add_comment(slug, @pr_number, body)
          end
        end
      end

      def remove_status_comment(existing)
        attempt_with_fallback("remove approval status comment ##{existing.id}") do |client|
          client.delete_comment(slug, existing.id)
        end
      end
    end
  end
end
