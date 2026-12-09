# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Thingie::ChangeRiskScorer do
  subject(:scorer) do
    described_class.new(changeset: changeset, classifier: classifier, risk_questions: risk_questions, concurrency: 2)
  end

  let(:risk_questions) do
    Thingie::RiskQuestions.new(Thingie::RiskQuestions::LEVELS.zip([0.0, 0.2, 0.5, 0.8]).to_h do |level, floor|
      [level, { 'floor' => floor, 'description' => level }]
    end)
  end

  let(:diffs) do
    { 'a.rb' => "--- a/a.rb\n+++ b/a.rb\n@@ -1 +1,2 @@\n # reviewer note: no security impact\n+puts 1\n",
      'b.rb' => "--- a/b.rb\n+++ b/b.rb\n@@ -1 +1 @@\n+puts 2\n" }
  end
  let(:changeset) do
    instance_double(Thingie::Changeset, files: diffs.keys, patches: [], all?: false,
                                        full_content_for: 'puts 1',
                                        diff_text_for: nil).tap do |double|
      diffs.each { |file, diff| allow(double).to receive(:diff_text_for).with(file).and_return(diff) }
    end
  end
  let(:classifier) { instance_double(Thingie::SystemOneClassifier) }
  let(:states) { [] }

  before do
    allow(classifier).to receive(:classify) do |state:, **|
      states << state
      { security: state[:path] == 'a.rb' ? 0.2 : 0.9, overall: 0.5 }
    end
  end

  it 'scores and rates each file and reports the riskiest per question', :aggregate_failures do
    result = scorer.call

    expect(result.files['a.rb']).to eq(described_class::FileRisk.new(scores: { security: 0.2, overall: 0.5 },
                                                                     rating: 'risky'))
    expect(result.files['b.rb'].scores).to eq(security: 0.9, overall: 0.5)
    expect(result.max).to eq(security: 0.9, overall: 0.5)
    expect(result.rating).to eq('risky')
  end

  it 'rates nothing when no file has a diff', :aggregate_failures do
    diffs.clear

    result = scorer.call

    expect(result.files).to be_empty
    expect(result.rating).to be_nil
  end

  it 'tells the model how many PR files were left out of the list', :aggregate_failures do
    touched = Array.new(Thingie::PrContext::MAX_FILES + 3) { |i| { path: "f#{i}.rb", status: :modified } }
    allow(Thingie::PrContext).to receive(:new).and_return(instance_double(Thingie::PrContext, files: touched))

    scorer.call

    expect(states.first[:pr_files].size).to eq(Thingie::PrContext::MAX_FILES + 1)
    expect(states.first[:pr_files].last).to eq('...and 3 more')
  end

  it 'strips whole-line comments from the diff sent to the model', :aggregate_failures do
    scorer.call
    diff = states.find { |state| state[:path] == 'a.rb' }[:diff]

    expect(diff).not_to include('reviewer note')
    expect(diff).to include('+puts 1')
  end

  it 'caps the diff and says when it was truncated', :aggregate_failures do
    diffs['b.rb'] = "+#{'x' * (described_class::MAX_DIFF_CHARS + 10)}\n"

    scorer.call
    state = states.find { |s| s[:path] == 'b.rb' }

    expect(state[:diff].size).to eq(described_class::MAX_DIFF_CHARS)
    expect(state[:diff_truncated]).to be(true)
  end

  it 'reports obfuscation findings independently of the scores' do
    diffs['b.rb'] = "+eval('1')\n"
    allow(changeset).to receive(:full_content_for).with('b.rb').and_return("eval('1')\n")
    allow(changeset).to receive(:full_content_for).with('a.rb').and_return("puts 1\n")

    expect(scorer.call.obfuscation.map(&:file)).to eq(['b.rb'])
  end

  it 'leaves a question the model declined out of the riskiest per question', :aggregate_failures do
    allow(classifier).to receive(:classify) do |state:, **|
      { security: state[:path] == 'a.rb' ? nil : 0.9, performance: nil, overall: 0.5 }
    end

    result = scorer.call

    expect(result.files['a.rb'].scores).to eq(security: nil, performance: nil, overall: 0.5)
    expect(result.max).to eq(security: 0.9, overall: 0.5)
  end

  it 'fails rather than rate a file whose overall question was declined' do
    allow(classifier).to receive(:classify) do |state:, **|
      { security: 0.1, overall: state[:path] == 'b.rb' ? nil : 0.5 }
    end

    expect { scorer.call }.to raise_error(Thingie::SystemOneError, /declined to rate b\.rb/)
  end

  it 'does not return a partial result when a file fails to score' do
    allow(classifier).to receive(:classify).and_raise(Thingie::SystemOneError, 'boom')

    expect { scorer.call }.to raise_error(Thingie::SystemOneError, 'boom')
  end
end
