#!/usr/bin/env ruby
# Remove source files from Palace.xcodeproj — the counterpart to
# pbxproj_add_swift.rb.
#
# Hand-editing project.pbxproj is forbidden (CLAUDE.md): a file lives in six
# places across two targets, and a partial removal leaves a dangling build file
# that fails the build with no useful message. This drops every reference the
# gem knows about and prunes the groups the removal empties. Groups that were
# already empty are left alone: the project carries some on purpose.
#
#   ruby scripts/pbxproj_remove_swift.rb FILE [FILE ...]
#   ruby scripts/pbxproj_remove_swift.rb --dry-run FILE
#   ruby scripts/pbxproj_remove_swift.rb --project DIR/Palace.xcodeproj FILE
#
# FILE is relative to the directory holding the project. The project need not
# exist on disk beside its sources, which is how pbxproj_replay.py edits a
# scratch copy during a merge.
require 'optparse'
require 'xcodeproj'

dry = false
project_path = File.expand_path('../Palace.xcodeproj', __dir__)
OptionParser.new do |o|
  o.banner = 'usage: pbxproj_remove_swift.rb [--dry-run] [--project P] FILE [FILE ...]'
  o.on('--dry-run', 'Report without writing') { dry = true }
  o.on('--project P', 'Project to edit (default: Palace.xcodeproj beside scripts/)') do |v|
    project_path = File.expand_path(v)
  end
end.parse!
paths = ARGV
abort('usage: pbxproj_remove_swift.rb [--dry-run] [--project P] FILE [FILE ...]') if paths.empty?

root = File.dirname(project_path)
project = Xcodeproj::Project.open(project_path)
wanted = paths.map { |p| p.sub(%r{\A\./}, '') }
removed = Hash.new(0)
emptied_candidates = []

project.files.dup.each do |ref|
  full = ref.real_path.to_s.sub("#{root}/", '')
  next unless wanted.include?(full)
  project.targets.each do |t|
    t.build_phases.each do |phase|
      next unless phase.respond_to?(:files)
      phase.files.dup.each do |bf|
        next unless bf.file_ref == ref
        phase.remove_build_file(bf)
        removed["#{full} (#{t.name})"] += 1
      end
    end
  end
  emptied_candidates << ref.parent if ref.parent.is_a?(Xcodeproj::Project::Object::PBXGroup)
  ref.remove_from_project
  removed["#{full} (file ref)"] += 1
end

# Prune only groups this removal emptied, walking up while each parent empties.
pruned = 0
gone = {}
until emptied_candidates.empty?
  group = emptied_candidates.shift
  next if gone[group.uuid] || group == project.main_group || !group.children.empty?
  gone[group.uuid] = true
  parent = group.parent
  group.remove_from_project
  pruned += 1
  emptied_candidates << parent if parent.is_a?(Xcodeproj::Project::Object::PBXGroup)
end

removed.keys.sort.each { |k| puts "  removed #{k}" }
puts "  pruned #{pruned} empty group(s)"
if dry
  puts "DRY RUN — not saved"
else
  project.save
  puts "saved #{project_path}"
end
