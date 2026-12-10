# frozen_string_literal: true

require 'cgi'
require 'octokit'

module Thingie
  module GitHub
    # Posts Thingie review results to a GitHub pull request. Resolves stale
    # Thingie review threads and collapses previous summary comments before
    # posting new feedback.
    class Commenter # rubocop:disable Metrics/ClassLength
      REVIEW_COMMENT_MARKER = '<!-- thingie-review-comment -->'
      # Marks the comment that states findings with no line of the diff to sit on, so a later run can hide it.
      OFF_DIFF_MARKER = '<!-- thingie-off-diff -->'
      # GitHub rejects comment bodies over 65,536 characters; stay well under.
      OFF_DIFF_BODY_LIMIT = 60_000
      CUT_NOTE = "\n\n…(cut: too long for one comment)"
      # Older runs wrapped a superseded summary in this; the repeat bar still reads those.
      OUTDATED_PREFIX = '<details><summary>Outdated review'
      OPEN_FINDINGS_SHOWN = 5
      UNCHECKED_NOTE = '_The second look at this finding did not complete, so it is posted as the first pass wrote it._'
      ANSWER_NOTE = '_Reply to acknowledge this: say how you fixed it, or why you are skipping it._'
      NEW_FINDINGS_SHOWN = 10
      # GitHub wants a body on a COMMENT review; the summary comment says the rest.
      REVIEW_BODY = 'Review'
      UNCONFIRMED_NOTE = "can't confirm this is resolved"
      REPLIED_FIXED_UNCONFIRMED_NOTE = "replied fixed, can't confirm"

      # Mirrors the default severity_scale in config/default.toml — used only
      # for human-facing labels in comments.
      SEVERITY_LABELS = { 1 => 'Critical', 2 => 'High', 3 => 'Medium', 4 => 'Low' }.freeze

      # Builds a commenter for a single pull request.
      #
      # @param token [String] the main GitHub token used for posting/updating comments
      # @param owner [String] the repository owner
      # @param repo [String] the repository name
      # @param pr_number [Integer] the pull request number
      # @param resolve_token [String, nil] optional PAT with write access, required to resolve
      #   review threads via GraphQL; falls back to `token` when absent (but resolution will
      #   fail for tokens that can't do it, e.g. `GITHUB_TOKEN`)
      # @param duplicate_filter [Thingie::DuplicateFilter, nil] drops findings that repeat another
      #   finding or a comment that is still open; findings are all posted when absent
      # @param open_finding_check [Thingie::OpenFindingCheck, nil] checks earlier findings that are still open
      #   against the current code, so fixed ones are not listed; every open finding is listed as is when absent
      # @param repeat_max_severity [Integer, nil] on a re-run, the least severe grade (1 = Critical) a new
      #   finding about code unchanged since the last review may have and still be posted; nil disables it
      # @param max_confidence [Integer, nil] the `[post_process] max_confidence` line. A finding the second look
      #   never graded is held to it on its own grade: past it, it is listed collapsed instead of getting a thread
      def initialize(token:, owner:, repo:, pr_number:, resolve_token: nil, duplicate_filter: nil,
                     open_finding_check: nil, repeat_max_severity: nil, max_confidence: nil)
        @duplicate_filter = duplicate_filter
        @open_finding_check = open_finding_check
        @repeat_max_severity = repeat_max_severity
        @max_confidence = max_confidence
        # auto_paginate so PRs with many files/comments aren't truncated to the
        # first page when validating diff lines or collapsing old summaries.
        @client = Octokit::Client.new(access_token: token, auto_paginate: true)
        # Resolving review threads (GraphQL resolveReviewThread) needs a
        # user-to-server token (a PAT). The Actions GITHUB_TOKEN and GitHub App
        # *installation* tokens can't and return "Resource not accessible by
        # integration". Use the resolve token when supplied, else the main token.
        # Treat blank as unset so an empty env var doesn't build an
        # unauthenticated client.
        @resolve_token = resolve_token.to_s.strip.empty? ? nil : resolve_token
        @owner = owner
        @repo = repo
        @pr_number = pr_number
      end

      # Posts the review to the pull request: resolves stale Thingie threads,
      # collapses previous summary comments, then posts either a summary
      # comment (no issues) or inline comments plus an off-diff summary.
      #
      # @param summary [String] the human-readable review summary text
      # @param report [Thingie::Report] the completed review report
      # @return [void]
      def post_review(summary:, report:)
        pr = @client.pull_request("#{@owner}/#{@repo}", @pr_number)
        commit_id = pr.head.sha
        open_threads = resolve_previous_threads
        previous = previous_summaries
        held_back = report.held_back_issues
        if report.issues.empty?
          summary = rerun_summary(summary, still_open(open_threads, commit_id), open_threads.any?)
          post_summary_comment([summary, quiet_findings_section(held_back)].compact.join("\n\n"))
        else
          new_issues = without_repeats(repeat_bar.call(report.issues, commit_id), open_threads)
          quiet, loud = new_issues.partition { |issue| lower_confidence?(issue) }
          off_diff, posted = post_inline_comments(loud, commit_id)
          post_off_diff_comment(off_diff)
          summary = run_summary(loud, posted, still_open(open_threads, commit_id), commit_id)
          post_summary_comment([summary, change_risk_section(report), quiet_findings_section(quiet + held_back)]
                                 .compact.join("\n\n"))
        end
        # Hide the earlier ones only now, so a failed run never leaves the thread without a summary.
        previous.each { |comment| minimize_comment(comment) }
      end

      private

      # Posts the findings on lines of the diff as one review, one comment each, so the author gets one
      # notification per run. GitHub's review-comment API only accepts line-based comments on diff
      # lines; returns the issues that couldn't be posted inline (off-diff), and for the rest a link to the
      # comment (nil when GitHub gave none). A finding whose text is about another file is never put on a line,
      # because its line numbers belong to that other file.
      #
      # @return [Array(Array<Thingie::Issue>, Hash{Thingie::Issue => String, nil})] `[off_diff, links]`
      def post_inline_comments(issues, commit_id)
        placed = issues.filter_map do |issue|
          line = issue.cited_other_file.nil? && first_diff_line(issue)
          [issue, line] if line
        end
        links = post_as_review(placed, commit_id) || post_each_inline(placed.map(&:first), commit_id)
        [issues.reject { |issue| links.key?(issue) }, links]
      end

      # When GitHub refuses the review as a whole, for instance because one line is no longer in the diff,
      # nothing was posted.
      #
      # @return [Hash{Thingie::Issue => String, nil}, nil] links to the comments, nil when GitHub refused the review
      def post_as_review(placed, commit_id)
        return {} if placed.empty?

        comments = placed.map { |issue, line| { path: issue.file, line: line, side: 'RIGHT', body: issue_body(issue) } }
        review = @client.create_pull_request_review("#{@owner}/#{@repo}", @pr_number,
                                                    commit_id: commit_id, event: 'COMMENT', body: REVIEW_BODY,
                                                    comments: comments)
        review_links(placed, review)
      rescue Octokit::Error => e
        warn "Could not post the findings as one review, posting them one at a time — #{e.message}"
        nil
      end

      # Matches the review's comments to the findings by file and body, since GitHub returns no ids for the
      # comments it creates with a review, and its review-comments listing carries no line number.
      def review_links(placed, review)
        urls = Hash.new { |hash, key| hash[key] = [] }
        @client.pull_request_review_comments("#{@owner}/#{@repo}", @pr_number, review.id).each do |comment|
          urls[[comment.path, comment.body.to_s.strip]] << comment.html_url
        end
        placed.to_h { |issue, _line| [issue, urls[[issue.file, issue_body(issue).strip]].shift] }
      rescue Octokit::Error => e
        warn "Could not fetch the review's comments to link them — #{e.message}"
        placed.to_h { |issue, _line| [issue, nil] }
      end

      def post_each_inline(issues, commit_id)
        issues.each_with_object({}) do |issue, links|
          posted = post_issue_inline(issue, commit_id)
          links[issue] = (posted if posted.is_a?(String)) if posted
        end
      end

      # The summary describes only this run. On a PR Thingie has reviewed before, "No changes recommended"
      # would read as if nothing had ever been flagged, so it says "No new changes recommended", or says
      # that earlier findings are still open when they are.
      def rerun_summary(summary, open_findings, had_open_threads)
        return summary unless had_open_threads || repeat_bar.reviewed_before?

        note = ReportRenderer::NO_NEW_CHANGES
        note = "#{note}\n\n#{open_findings_list(open_findings)}" if open_findings.any?
        return summary.sub(ReportRenderer::NO_CHANGES, note) if summary.include?(ReportRenderer::NO_CHANGES)

        "#{summary}\n\n#{note}"
      end

      # The short summary of a run that had findings. "No new changes recommended" when they were all repeats
      # or held back, so every push gets a visible result, and the earlier findings that are still open.
      def run_summary(new_issues, links, open_findings, commit_id)
        posted = new_issues.size
        findings = posted == 1 ? 'finding' : 'findings'
        headline = posted.positive? ? "**⚠️ #{posted} new #{findings}, posted as review comments**" : ReportRenderer::NO_NEW_CHANGES
        parts = [Context.reviewed_marker(commit_id), headline]
        parts << new_findings_list(new_issues, links) if posted.positive?
        parts << open_findings_list(open_findings) if open_findings.any?
        parts.join("\n\n")
      end

      # The full report, which already carries this, is only posted when there are no findings.
      def change_risk_section(report)
        ChangeRiskSection.new(report.change_risk).to_md if report.change_risk
      end

      # The open threads minus the ones the code shows are fixed, each paired with a note when the thread's replies
      # say it was fixed or skipped, or the check could not tell. A failed check lists every thread as it is, and
      # says so.
      #
      # @return [Array<Array(Hash, String)>] `[thread, note]` pairs; the note is nil when there is nothing to add
      def still_open(open_threads, commit_id)
        return open_threads.map { |thread| [thread, nil] } if open_threads.empty? || @open_finding_check.nil?

        statuses = check_open_threads(open_threads, commit_id)
        open_threads.filter_map do |thread|
          result = statuses[thread['id']]
          [thread, open_note(result)] unless result&.status == OpenFindingCheck::FIXED
        end
      rescue StandardError => e
        warn "Could not check whether earlier findings are fixed, listing them all as open — #{e.class}: #{e.message}"
        open_threads.map { |thread| [thread, nil] }
      end

      # What to say next to a finding that is still listed: what its thread's last reply claims, and whether the
      # code backs it up.
      def open_note(result)
        return if result.nil?

        case [result.reply, result.status]
        in [:skipped, _] then 'replied skip'
        in [:fixed, :unsure] then REPLIED_FIXED_UNCONFIRMED_NOTE
        in [:fixed, _] then 'replied fixed, still looks open'
        in [_, :unsure] then UNCONFIRMED_NOTE
        else nil
        end
      end

      def check_open_threads(open_threads, commit_id)
        findings = open_threads.map do |thread|
          open_comment_for(thread).merge(id: thread['id'], replies: replies_on(thread))
        end
        @open_finding_check.call(findings) { |path| file_content_at(path, commit_id) }
      end

      # @return [String, nil] the file as of the commit, or nil when the commit has no such file
      def file_content_at(path, commit_id)
        file = @client.contents("#{@owner}/#{@repo}", path: path, ref: commit_id)
        file[:content].to_s.unpack1('m').force_encoding('UTF-8').scrub
      rescue Octokit::NotFound
        nil
      end

      # The findings this run posted, each with its severity and a link to its comment. One that is not on a
      # line of the diff has no comment of its own, so it points at the collapsed comment instead.
      def new_findings_list(new_issues, links)
        names = short_names(new_issues.map { |issue| issue.cited_other_file || issue.file })
        lines = new_issues.first(NEW_FINDINGS_SHOWN).map { |issue| new_finding_line(issue, links, names) }
        extra = new_issues.size - NEW_FINDINGS_SHOWN
        lines << "- and #{extra} more" if extra.positive?
        lines.join("\n")
      end

      def new_finding_line(issue, links, names)
        url = links[issue]
        title = url ? "[#{issue.title}](#{url})" : issue.title
        place = links.key?(issue) ? '' : ', not on a changed line'
        "- **#{severity_label(issue.severity)}:** #{title} (`#{names[issue.cited_other_file || issue.file]}`)#{place}"
      end

      def also_found_note(issue)
        "Also found in #{issue.also_found.map { |location| "`#{location}`" }.join(', ')}."
      end

      # Each path as its file name, or `folder/name` when another path in the list has the same name:
      # `lib/thingie/reviewer.rb` → `reviewer.rb`, but `streaks/users_controller.rb` beside
      # `user_popover/users_controller.rb`.
      def short_names(paths)
        paths.to_h do |path|
          name = File.basename(path.to_s)
          shared = paths.any? { |other| other != path && File.basename(other.to_s) == name }
          [path, shared ? File.join(File.basename(File.dirname(path.to_s)), name) : name]
        end
      end

      # The findings from earlier runs that are still open, each with its severity and a link to its comment.
      def open_findings_list(open_findings)
        names = short_names(open_findings.map { |thread, _note| thread['path'] })
        lines = open_findings.first(OPEN_FINDINGS_SHOWN).map { |thread, note| open_finding_line(thread, note, names) }
        extra = open_findings.size - OPEN_FINDINGS_SHOWN
        lines << "- and #{extra} more" if extra.positive?
        "**Still open from earlier reviews (#{open_findings.size}):**\n\n#{lines.join("\n")}"
      end

      def open_finding_line(thread, note, names)
        comment = thread.dig('comments', 'nodes', 0) || {}
        match = comment['body'].to_s.match(/\*\*\[(\w+)\] (.+?)\*\*/)
        severity, title = match ? match.captures : ['Finding', 'An earlier finding']
        label = comment['url'] ? "[#{title}](#{comment['url']})" : title
        line = "- **#{severity}:** #{label} (`#{names[thread['path']]}`)"
        note ? "#{line}, #{note}" : line
      end

      def repeat_bar
        RepeatBar.new(client: @client, repo: "#{@owner}/#{@repo}", pr_number: @pr_number,
                      max_severity: @repeat_max_severity, marker: REVIEW_COMMENT_MARKER)
      end

      # Findings that repeat another finding, a comment that is still open, or one a person answered and
      # then resolved are dropped: a finding the author already argued against comes back reworded once the
      # thread is closed. If the check itself fails, everything is posted and the failure is reported, so a
      # broken check never hides a finding.
      def without_repeats(issues, open_threads)
        return issues unless @duplicate_filter

        answered = @answered_threads.to_a.map { |thread| answered_comment_for(thread) }
        @duplicate_filter.call(issues, open_threads.map { |thread| open_comment_for(thread) } + answered)
      rescue StandardError => e
        warn "Could not check for repeated findings, posting all of them — #{e.class}: #{e.message}"
        issues
      end

      # The replies after the finding's own comment, as `login: text`, leaving out Thingie's own comments.
      def replies_on(thread)
        thread.dig('comments', 'nodes').to_a.drop(1).filter_map do |reply|
          body = reply['body'].to_s
          "#{reply.dig('author', 'login')}: #{body}" unless body.include?(REVIEW_COMMENT_MARKER)
        end
      end

      def answered_comment_for(thread)
        comment = open_comment_for(thread)
        comment.merge(text: "#{comment[:text]}\n\nAnswered: #{replies_on(thread).join(' | ')}")
      end

      def open_comment_for(thread)
        body = thread.dig('comments', 'nodes', 0, 'body').to_s.sub(REVIEW_COMMENT_MARKER, '')
        { file: thread['path'], line: thread['line'], text: body.sub(%r{<details>.*?</details>}m, '').strip }
      end

      # Issues outside the diff can't be inline comments. State them plainly in one comment, each with the
      # place it is about; a later run hides the comment the way GitHub hides an outdated one.
      def post_off_diff_comment(issues)
        off_diff_bodies(issues.map { |issue| off_diff_entry(issue) }).each do |body|
          @client.add_comment("#{@owner}/#{@repo}", @pr_number, body)
        end
      end

      # Packs the entries into as few comments as fit under OFF_DIFF_BODY_LIMIT, each starting with the marker.
      def off_diff_bodies(entries)
        entries.each_with_object([]) do |entry, bodies|
          entry = shortened_entry(entry)
          if bodies.any? && bodies.last.size + 2 + entry.size <= OFF_DIFF_BODY_LIMIT
            bodies.last << "\n\n" << entry
          else
            bodies << "#{OFF_DIFF_MARKER}\n\n#{entry}"
          end
        end
      end

      # An entry too big for one comment is cut at a paragraph break, so markup stays whole.
      def shortened_entry(entry)
        room = OFF_DIFF_BODY_LIMIT - OFF_DIFF_MARKER.size - 2 - CUT_NOTE.size
        return entry if entry.size <= room

        cut = entry[0, room].rindex("\n\n") || room
        "#{entry[0, cut]}#{CUT_NOTE}"
      end

      # A finding the second look never graded is held to `max_confidence` on its own grade, except a Critical,
      # which always gets a thread. Ones the critic graded past it arrive separately, as held-back findings.
      def lower_confidence?(issue)
        confidence = Integer(issue.confidence, exception: false)
        return false if Integer(issue.severity, exception: false) == 1

        issue.unchecked? && !@max_confidence.nil? && !confidence.nil? && confidence > @max_confidence
      end

      # Findings held back after the critic pass, folded into one section of the summary: a line each, with the
      # finding's text folded under its line, so the section stays short even with many.
      def quiet_findings_section(issues)
        return if issues.empty?

        entries = issues.map { |issue| quiet_entry(issue) }
        noun = issues.one? ? 'finding' : 'findings'
        heading = "#{issues.size} #{noun} not posted as review comments"
        "<details><summary>#{heading}</summary>\n\n#{entries.join("\n\n")}\n\n</details>"
      end

      def quiet_entry(issue)
        line = issue.affected_lines.first&.start_line
        location = issue.cited_other_file || [issue.file, line].compact.join(':')
        label = [severity_label(issue.severity), html_text(issue.title), "<code>#{CGI.escapeHTML(location)}</code>"]
        body = [issue.details_markdown, (UNCHECKED_NOTE if issue.unchecked?)].compact.join("\n\n")
        "<details><summary>#{label.join(' · ')}</summary>\n\n#{body}\n\n</details>"
      end

      # Markdown does not render inside <summary>, so backticked code becomes <code>.
      def html_text(text)
        CGI.escapeHTML(text.to_s).gsub(/`([^`]+)`/, '<code>\\1</code>')
      end

      def off_diff_entry(issue)
        cited = issue.cited_other_file
        line = issue.affected_lines.first&.start_line
        location = cited || [issue.file, line].compact.join(':')
        heading = "**[#{severity_label(issue.severity)}] #{issue.title}** (`#{location}`)"
        [heading, issue.details_markdown].compact.join("\n\n")
      end

      # Posts the finding once, on the first of its lines GitHub accepts. A finding citing lines 36 and 42
      # gets one comment on 36, not one on each.
      #
      # @return [String, true, nil] the link to the comment, true when it had none, nil when the finding is
      #   not on a line of the diff
      def post_issue_inline(issue, commit_id)
        issue.affected_lines.lazy.filter_map { |range| post_on_range(issue, commit_id, range) }.first
      end

      def first_diff_line(issue)
        issue.affected_lines.lazy.filter_map { |range| diff_line(issue, range) }.first
      end

      def diff_line(issue, range)
        return unless range.start_line

        line = range.end_line || range.start_line
        line if line_in_diff?(issue.file, line)
      end

      def post_on_range(issue, commit_id, range)
        line = diff_line(issue, range)
        return unless line

        create_inline_comment(issue, commit_id, line)&.html_url || true
      rescue Octokit::Error, Faraday::Error => e
        # Any API failure on one comment leaves that finding to the off-diff comment instead of aborting the run.
        warn "Could not post comment on #{issue.file}:#{line} — #{e.message}"
        nil
      end

      def create_inline_comment(issue, commit_id, line)
        @client.create_pull_request_comment(
          "#{@owner}/#{@repo}",
          @pr_number,
          issue_body(issue),
          commit_id,
          issue.file,
          line, # Octokit 9: 6th positional is the new-side line number
          { side: 'RIGHT' }
        )
      end

      def post_summary_comment(summary)
        body = summary.include?(Context::SUMMARY_MARKER) ? summary : "#{summary}\n\n#{Context::SUMMARY_MARKER}"
        @client.add_comment("#{@owner}/#{@repo}", @pr_number, body)
      end

      def severity_label(severity)
        SEVERITY_LABELS.fetch(severity, "Severity #{severity}")
      end

      def line_in_diff?(file, line)
        # When the diff can't be fetched, treat nothing as commentable so the
        # issue falls back to the summary rather than risking a 422 per line.
        return false unless commentable_lines

        commentable_lines.fetch(file, Set.new).include?(line)
      end

      # Maps each changed file to the set of new-side line numbers GitHub will
      # accept inline comments on (added and context lines within diff hunks).
      # Returns nil when the diff can't be fetched.
      def commentable_lines
        return @commentable_lines if defined?(@commentable_lines)

        files = @client.pull_request_files("#{@owner}/#{@repo}", @pr_number)
        @commentable_lines = files.each_with_object({}) do |file, hash|
          hash[file.filename] = DiffLines.new_side(file.patch) if file.patch
        end
      rescue Octokit::Error => e
        warn "Could not fetch PR diff to validate comment lines — #{e.message}"
        @commentable_lines = nil
      end

      def issue_body(issue)
        tags = "Tags: #{issue.tags.join(', ')}" unless issue.tags.to_a.empty?
        [
          REVIEW_COMMENT_MARKER,
          "**[#{severity_label(issue.severity)}] #{issue.title}**",
          issue.details_markdown,
          (UNCHECKED_NOTE if issue.unchecked?),
          (also_found_note(issue) if issue.also_found.any?),
          issue.evidence_block,
          tags,
          ANSWER_NOTE
        ].compact.join("\n\n")
      end

      # Resolve Thingie's own review threads whose anchor line is outdated, meaning the code it
      # commented on changed. A thread is never resolved just because the model did not repeat the
      # finding on a later run: it samples a different set of issues each time, and the code is
      # unchanged. Threads are identified by the REVIEW_COMMENT_MARKER in their first comment, so
      # this works even with the default Actions GITHUB_TOKEN (which can't read /user to learn the
      # bot's login). Returns the Thingie threads that are still open.
      def resolve_previous_threads
        # Resolve each thread independently so one failure doesn't strand the
        # rest; tally failures with an explicit loop (not #count) to keep the
        # API side effects out of a query method.
        unresolved = 0
        threads = fetch_review_threads.select { |thread| thingie_thread?(thread) }
        threads.each { |thread| unresolved += 1 unless resolve_thread(thread) }
        warn_thread_resolution_failure(unresolved) if unresolved.positive?
        open, closed = threads.partition { |thread| !thread['isResolved'] && !thread['isOutdated'] }
        @answered_threads = closed.select { |thread| replies_on(thread).any? }
        open
      rescue StandardError => e
        warn "Could not fetch previous review threads — #{e.message}"
        []
      end

      def warn_thread_resolution_failure(count)
        message = @resolve_error&.message
        warn "Could not resolve #{count} previous review thread(s) — #{message}"
        return unless message.to_s.include?('not accessible')

        # Covers both "by integration" (GITHUB_TOKEN / App installation token)
        # and "by personal access token" (fine-grained PAT lacking access).
        warn 'resolveReviewThread needs a user token with write access. ' \
             'GITHUB_TOKEN and GitHub App installation tokens cannot; ' \
             'fine-grained PATs are unreliable and need org approval for write. ' \
             'Use a classic PAT with the `repo` scope (SSO-authorized if your ' \
             'org requires it) in --resolve-token / THINGIE_RESOLVE_TOKEN.'
      end

      def graphql_client
        @graphql_client ||= GraphqlClient.new(resolve_client)
      end

      # A separate Octokit client for GraphQL thread resolution when a resolve
      # token is configured; otherwise the main client.
      def resolve_client
        return @client unless @resolve_token

        Octokit::Client.new(access_token: @resolve_token, auto_paginate: true)
      end

      def fetch_review_threads
        graphql_client.review_threads(
          owner: @owner,
          repo: @repo,
          pr_number: @pr_number
        )
      end

      # Returns true when the thread needs no action or was resolved; false (and
      # records the error) when the resolve call itself failed.
      def resolve_thread(thread)
        return true if thread['isResolved'] || !thread['isOutdated']

        graphql_client.resolve_thread(thread['id'])
        true
      rescue StandardError => e
        @resolve_error = e
        false
      end

      def thingie_thread?(thread)
        first_comment = thread.dig('comments', 'nodes', 0)
        first_comment && first_comment['body'].to_s.include?(REVIEW_COMMENT_MARKER)
      end

      # An earlier run's summary and off-diff comments are hidden behind GitHub's own "outdated" toggle,
      # and otherwise left as they were, so the thread shows one summary without wrapping older ones.
      def previous_summaries
        @client.issue_comments("#{@owner}/#{@repo}", @pr_number).select do |comment|
          body = comment.body.to_s
          next false if body.start_with?(OUTDATED_PREFIX)

          body.include?(Context::SUMMARY_MARKER) || body.start_with?(OFF_DIFF_MARKER)
        end
      end

      def minimize_comment(comment)
        graphql_client.minimize_comment(comment.node_id)
      rescue StandardError => e
        warn "Could not hide previous summary ##{comment.id} — #{e.message}"
      end
    end
  end
end
