#!/usr/bin/env ruby
# frozen_string_literal: true

# Describe a project file in UUID-free terms, for scripts/pbxproj_replay.py.
#
#   pbxproj_inspect.rb dump PROJECT.pbxproj
#   pbxproj_inspect.rb set-settings PROJECT.pbxproj CHANGES.json
#
# `dump` prints JSON with four keys:
#   members   path => sorted "Target:PhaseISA" entries; a file in no build
#             phase maps to []. A build file with its own settings carries
#             them, since pbxproj_add_swift.rb cannot recreate them.
#   configs   XCBuildConfiguration UUID => buildSettings
#   residual  every other object by UUID, minus what membership owns: the
#             build phases' `files`, every PBXBuildFile, PBXFileReference and
#             PBXGroup, and each configuration's buildSettings
#   files     path => [parent group hierarchy path, name, sourceTree]
#   groups    sorted "hierarchy|name|path|sourceTree" lines, one per group
#
# Paths are relative to the directory holding the .xcodeproj, so a copy of
# the project in a scratch directory reports the same paths as the checkout.
#
# `set-settings` applies [{"config": UUID, "key": K, "value": V|null}, ...];
# null deletes the key.

require 'json'
require 'pathname'

begin
  require 'xcodeproj'
rescue LoadError
  warn 'ERROR: xcodeproj gem not installed. Run: gem install xcodeproj'
  exit 1
end

def open_project(pbxproj)
  Xcodeproj::Project.open(File.dirname(File.expand_path(pbxproj)))
end

def ref_key(ref, project_dir)
  return "proxy:#{ref.path}" if ref.is_a?(Xcodeproj::Project::Object::PBXReferenceProxy)

  Pathname.new(ref.real_path).relative_path_from(project_dir).to_s
rescue StandardError
  "unresolved:#{ref.display_name}"
end

def members(project)
  project_dir = Pathname.new(project.project_dir)
  out = Hash.new { |h, k| h[k] = [] }
  project.files.each { |f| out[ref_key(f, project_dir)] }
  project.targets.each do |target|
    target.build_phases.each do |phase|
      next unless phase.respond_to?(:files)

      phase.files.each do |bf|
        key = if bf.file_ref
                ref_key(bf.file_ref, project_dir)
              elsif bf.product_ref
                "product:#{bf.product_ref.product_name}"
              else
                "unresolved-build-file:#{bf.uuid}"
              end
        entry = "#{target.name}:#{phase.isa}"
        entry += " #{JSON.generate(bf.settings)}" if bf.settings && !bf.settings.empty?
        out[key] << entry
      end
    end
  end
  out.transform_values(&:sort).sort.to_h
end

OWNED_BY_MEMBERSHIP = %w[PBXBuildFile PBXFileReference PBXGroup].freeze

def residual_and_configs(pbxproj)
  raw = Xcodeproj::Plist.read_from_path(pbxproj)
  residual = {}
  configs = {}
  raw['objects'].each do |uuid, obj|
    isa = obj['isa']
    next if OWNED_BY_MEMBERSHIP.include?(isa)

    copy = obj.dup
    copy.delete('files') if isa.end_with?('BuildPhase')
    configs[uuid] = copy.delete('buildSettings') || {} if isa == 'XCBuildConfiguration'
    residual[uuid] = copy
  end
  residual['__top__'] = raw.reject { |k, _| k == 'objects' }
  [residual.sort.to_h, configs.sort.to_h]
end

def layout(project)
  project_dir = Pathname.new(project.project_dir)
  files = project.files.to_h do |f|
    parent = f.parent.respond_to?(:hierarchy_path) ? f.parent.hierarchy_path.to_s : ''
    [ref_key(f, project_dir), [parent, f.name, f.source_tree]]
  end
  groups = project.objects.grep(Xcodeproj::Project::Object::PBXGroup).map do |g|
    [g.hierarchy_path, g.name, g.path, g.source_tree].join('|')
  end
  [files.sort.to_h, groups.sort]
end

def dump(pbxproj)
  project = open_project(pbxproj)
  residual, configs = residual_and_configs(pbxproj)
  files, groups = layout(project)
  puts JSON.generate(
    'members' => members(project),
    'configs' => configs,
    'residual' => residual,
    'files' => files,
    'groups' => groups
  )
end

def set_settings(pbxproj, changes_path)
  project = open_project(pbxproj)
  JSON.parse(File.read(changes_path)).each do |change|
    config = project.objects_by_uuid[change['config']]
    unless config.is_a?(Xcodeproj::Project::Object::XCBuildConfiguration)
      warn "ERROR: no build configuration #{change['config']}"
      exit 1
    end
    if change['value'].nil?
      config.build_settings.delete(change['key'])
    else
      config.build_settings[change['key']] = change['value']
    end
  end
  project.save
end

case ARGV[0]
when 'dump'
  dump(ARGV.fetch(1))
when 'set-settings'
  set_settings(ARGV.fetch(1), ARGV.fetch(2))
else
  warn 'usage: pbxproj_inspect.rb dump PBXPROJ | set-settings PBXPROJ CHANGES.json'
  exit 1
end
