require "compress/gzip"
require "http/client"

require "../../chem"

# Optional Chemical Component Dictionary (CCD) support for PDB.
#
# ```
# require "chem"
# require "chem/pdb/ccd"
#
# # One component — cache hit or download; appends to the local dictionary
# # by default (`persist: false` keeps it in memory only):
# res_t = Chem::PDB::CCD.fetch("ATP")
#
# # Full dictionary for PDB.read auto-registration of many HETs:
# Chem::PDB::CCD.setup
# structure = Chem::Structure.from_pdb("1uyk.pdb")
# ```
#
# ### Cache location
#
# Default (shared user cache, not the project tree):
#
# * `CHEM_CCD_CACHE` if set
# * else `$XDG_CACHE_HOME/chem/ccd` or `~/.cache/chem/ccd` (Unix)
# * else `%LOCALAPPDATA%/chem/ccd` (Windows)
#
# Override in code with `CCD.cache_dir = path`. Files: `components.cif`
# (dictionary) and `components.idx` (sorted fixed-size binary index).
#
# ### Index format (`components.idx`)
#
# Binary, little-endian, sorted by component id for binary search:
#
# * header (16 bytes): magic `CCDI`, version, name field width (8),
#   record count, reserved
# * records (16 bytes each): 8-byte NUL-padded name + `UInt64` byte
#   offset into `components.cif`
#
# Lookups seek one record at a time (~16 probes for 50k entries); the
# index is never loaded wholesale into memory.
#
# ### What gets downloaded
#
# * `#fetch(name)` — that component’s mmCIF only
#   (`…/chem_comp/<last>/<id>/<id>.cif`). With `persist: true` (default),
#   appends the block to `components.cif` and updates the index.
# * `#setup` — the entire CCD (`components.cif.gz`) + rebuilds the index.
#
# `PDB.read` calls `register_missing_templates` before
# `apply_templates`. Without a local dictionary/index, that call is a
# no-op and only the preloaded templates are used.
module Chem::PDB::CCD
  VERSION             = 1_u16
  NAME_BYTES          = 8_u16
  HEADER_BYTES        = 16
  RECORD_BYTES        = 16 # NAME_BYTES + sizeof(UInt64)
  DICTIONARY_FILENAME = "components.cif"
  INDEX_FILENAME      = "components.idx"
  DOWNLOAD_URL        = "https://files.wwpdb.org/pub/pdb/data/monomers/components.cif.gz"
  # Individual files use the last character of the id as hash directory.
  COMPONENT_URL = "https://files.wwpdb.org/pub/pdb/refdata/chem_comp/%s/%s/%s.cif"
  INDEX_MAGIC   = StaticArray[0x43_u8, 0x43_u8, 0x44_u8, 0x49_u8] # "CCDI"

  @@cache_dir : Path?

  def self.loaded? : Bool
    true
  end

  def self.cache_dir : Path
    @@cache_dir ||= default_cache_dir
  end

  def self.cache_dir=(dir : Path | String) : Path
    @@cache_dir = Path[dir]
    cache_dir
  end

  def self.dictionary_path : Path
    cache_dir / DICTIONARY_FILENAME
  end

  def self.index_path : Path
    cache_dir / INDEX_FILENAME
  end

  def self.cached? : Bool
    File.file?(dictionary_path) && File.file?(index_path)
  end

  def self.includes?(name : String) : Bool
    return false if name.bytesize > NAME_BYTES || name.bytes.includes?(0_u8)
    !find_offset(name).nil?
  end

  # Downloads the dictionary if missing and builds the offset index if
  # missing. Pass `force: true` to redo both.
  def self.setup(*, force : Bool = false) : Nil
    download_dictionary(force: force) if force || !File.file?(dictionary_path)
    build_index(force: force) if force || !File.file?(index_path)
  end

  def self.download_dictionary(*, force : Bool = false) : Nil
    return if !force && File.file?(dictionary_path)

    Dir.mkdir_p(cache_dir)
    gz_path = cache_dir / "#{DICTIONARY_FILENAME}.gz"
    HTTP::Client.get(DOWNLOAD_URL) do |response|
      unless response.success?
        raise Error.new("Failed to download CCD dictionary \
                         (HTTP #{response.status_code})")
      end
      File.open(gz_path, "w") do |file|
        IO.copy(response.body_io, file)
      end
    end

    File.open(gz_path, "r") do |gz_file|
      Compress::Gzip::Reader.open(gz_file) do |gzip|
        File.open(dictionary_path, "w") do |out_file|
          IO.copy(gzip, out_file)
        end
      end
    end
    File.delete(gz_path) if File.exists?(gz_path)
  end

  def self.build_index(*, force : Bool = false) : Nil
    return if !force && File.file?(index_path)
    raise Error.new("CCD dictionary not found at #{dictionary_path}") unless File.file?(dictionary_path)

    Dir.mkdir_p(cache_dir)
    entries = scan_dictionary_offsets(dictionary_path)
    entries.sort_by!(&.[0])
    write_index(entries)
  end

  # Returns one residue template without registering it.
  #
  # Uses the local dictionary when *name* is indexed. Otherwise, if
  # *download* is `true` (default), downloads that one component mmCIF
  # from wwPDB. With `persist: true` (default), appends the block to
  # `components.cif` and updates the index; with `persist: false`, the
  # result exists only in memory for this call.
  #
  # Never writes to `Templates::Registry`.
  def self.fetch(name : String, *, persist : Bool = true, download : Bool = true) : Templates::Residue
    if offset = find_offset(name)
      return parse_component(read_component_block(offset))
    end
    raise Error.new("Unknown CCD component #{name}") unless download
    import(name, download_component_cif(name), persist: persist)
  end

  # Parses *content* (one CCD `data_` block) into a residue template.
  # With `persist: true`, appends it to the local dictionary and index.
  # Used by `#fetch` after download; also handy for tests/offline use.
  # Does not register into `Templates::Registry`.
  def self.import(name : String, source : IO::Memory, *, persist : Bool = true) : Templates::Residue
    source.rewind
    res_t = parse_component(source)
    append_component(name, source) if persist && !includes?(name)
    res_t
  end

  def self.component_url(name : String) : String
    hash = name[-1].to_s
    COMPONENT_URL % {hash, name, name}
  end

  # Registers templates from the local CCD cache for any residue in
  # *structure* missing from *registry*. Never downloads.
  def self.register_missing_templates(
    structure : Structure,
    into registry : Templates::Registry = Templates::Registry.default,
  ) : Nil
    return unless cached?

    names = Set(String).new
    structure.residues.each { |residue| names << residue.name }
    names.each do |name|
      next if registry[name]?
      if offset = find_offset(name)
        registry << parse_component(read_component_block(offset))
      end
    end
  end

  private def self.default_cache_dir : Path
    if path = ENV["CHEM_CCD_CACHE"]?
      return Path[path]
    end

    {% if flag?(:win32) %}
      if local = ENV["LOCALAPPDATA"]?
        return Path[local] / "chem" / "ccd"
      end
    {% else %}
      if xdg = ENV["XDG_CACHE_HOME"]?.presence
        return Path[xdg] / "chem" / "ccd"
      end
    {% end %}

    Path.home / ".cache" / "chem" / "ccd"
  end

  # Streams the component mmCIF into memory. Nothing is written to disk here.
  private def self.download_component_cif(name : String) : IO::Memory
    buffer = IO::Memory.new
    HTTP::Client.get(component_url(name)) do |response|
      unless response.success?
        raise Error.new("Failed to download CCD component #{name} \
                         (HTTP #{response.status_code})")
      end
      IO.copy(response.body_io, buffer)
    end
    buffer.rewind
    buffer
  end

  private def self.append_component(name : String, source : IO::Memory) : Nil
    validate_component_name!(name)
    Dir.mkdir_p(cache_dir)
    unless File.file?(dictionary_path)
      File.touch(dictionary_path)
    end

    offset = File.size(dictionary_path).to_u64
    File.open(dictionary_path, "a") do |io|
      source.rewind
      IO.copy(source, io)
      bytes = source.to_slice
      io << '\n' unless bytes.empty? || bytes[bytes.size - 1] == '\n'.ord
    end

    entries = File.file?(index_path) ? read_index_entries : [] of {String, UInt64}
    entries << {name, offset}
    entries.sort_by!(&.[0])
    write_index(entries)
  end

  private def self.scan_dictionary_offsets(path : Path) : Array({String, UInt64})
    entries = [] of {String, UInt64}
    File.open(path, "r") do |file|
      loop do
        offset = file.pos.to_u64
        line = file.gets
        break unless line
        if line.starts_with?("data_")
          name = line[5..].strip
          next if name.empty?
          validate_component_name!(name)
          entries << {name, offset}
        end
      end
    end
    entries
  end

  private def self.validate_component_name!(name : String) : Nil
    if name.bytesize > NAME_BYTES
      raise Error.new("CCD component id #{name.inspect} exceeds \
                       #{NAME_BYTES}-byte index field")
    end
    if name.bytes.includes?(0_u8)
      raise Error.new("CCD component id #{name.inspect} contains a NUL byte")
    end
  end

  private def self.find_offset(name : String) : UInt64?
    return nil unless File.file?(index_path)
    return nil if name.bytesize > NAME_BYTES || name.bytes.includes?(0_u8)

    File.open(index_path, "r") do |file|
      count = read_index_header(file)
      return nil if count.zero?

      low = 0_u32
      high = count
      while low < high
        mid = low + (high - low) // 2
        mid_name, mid_offset = read_index_record(file, mid)
        cmp = mid_name <=> name
        if cmp == 0
          return mid_offset
        elsif cmp < 0
          low = mid + 1
        else
          high = mid
        end
      end
      nil
    end
  end

  private def self.read_index_header(file : File) : UInt32
    magic = Bytes.new(4)
    file.read_fully(magic)
    4.times do |i|
      unless magic[i] == INDEX_MAGIC[i]
        raise Error.new("Invalid CCD index magic in #{index_path}")
      end
    end

    version = file.read_bytes(UInt16, IO::ByteFormat::LittleEndian)
    raise Error.new("Unsupported CCD index version #{version}") unless version == VERSION

    name_bytes = file.read_bytes(UInt16, IO::ByteFormat::LittleEndian)
    raise Error.new("Unexpected CCD index name width #{name_bytes}") unless name_bytes == NAME_BYTES

    count = file.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
    file.read_bytes(UInt32, IO::ByteFormat::LittleEndian) # reserved
    count
  end

  private def self.read_index_record(file : File, index : UInt32) : {String, UInt64}
    file.pos = HEADER_BYTES + index.to_i64 * RECORD_BYTES
    name_buf = Bytes.new(NAME_BYTES.to_i)
    file.read_fully(name_buf)
    name_len = name_buf.index(0_u8) || NAME_BYTES.to_i
    name = String.new(name_buf[0, name_len])
    offset = file.read_bytes(UInt64, IO::ByteFormat::LittleEndian)
    {name, offset}
  end

  private def self.read_index_entries : Array({String, UInt64})
    File.open(index_path, "r") do |file|
      count = read_index_header(file)
      Array({String, UInt64}).new(count.to_i) do |i|
        read_index_record(file, i.to_u32)
      end
    end
  end

  private def self.write_index(entries : Array({String, UInt64})) : Nil
    File.open(index_path, "w") do |io|
      INDEX_MAGIC.each { |byte| io.write_byte(byte) }
      io.write_bytes(VERSION, IO::ByteFormat::LittleEndian)
      io.write_bytes(NAME_BYTES, IO::ByteFormat::LittleEndian)
      io.write_bytes(entries.size.to_u32, IO::ByteFormat::LittleEndian)
      io.write_bytes(0_u32, IO::ByteFormat::LittleEndian) # reserved

      entries.each do |name, offset|
        validate_component_name!(name)
        name_buf = Bytes.new(NAME_BYTES.to_i, 0_u8)
        name.to_slice.copy_to(name_buf)
        io.write(name_buf)
        io.write_bytes(offset, IO::ByteFormat::LittleEndian)
      end
    end
  end

  # Copies one `data_` block from the local dictionary into memory.
  private def self.read_component_block(offset : UInt64) : IO::Memory
    buffer = IO::Memory.new
    File.open(dictionary_path, "r") do |file|
      file.pos = offset
      first = true
      while line = file.gets
        break if !first && line.starts_with?("data_")
        first = false
        buffer.puts line
      end
    end
    buffer.rewind
    buffer
  end

  private def self.parse_component(source : IO) : Templates::Residue
    ComponentParser.new(source).to_residue_template
  end

  # Minimal mmCIF parser for a single CCD `data_` block.
  private class ComponentParser
    record AtomRow, name : String, element : Element, charge : Int32
    record BondRow, lhs : String, rhs : String, order : BondOrder

    @id : String?
    @description : String?
    @type : ResidueType = :other
    @atoms = [] of AtomRow
    @bonds = [] of BondRow

    def initialize(source : IO)
      parse(source)
    end

    def to_residue_template : Templates::Residue
      id = @id || raise Error.new("CCD component missing _chem_comp.id")
      raise Error.new("CCD component #{id} has no atoms") if @atoms.empty?

      neighbors = Hash(String, Array(Element)).new { |h, k| h[k] = [] of Element }
      @bonds.each do |bond|
        lhs = atom_row(bond.lhs)
        rhs = atom_row(bond.rhs)
        neighbors[lhs.name] << rhs.element
        neighbors[rhs.name] << lhs.element
      end

      atom_ts = @atoms.map do |atom|
        Templates::Atom.new(
          atom.name,
          atom.element,
          neighbors[atom.name],
          atom.charge,
        )
      end
      atom_table = atom_ts.index_by(&.name)
      bond_ts = @bonds.map do |bond|
        Templates::Bond.new(atom_table[bond.lhs], atom_table[bond.rhs], bond.order)
      end

      if bond_ts.empty? && atom_ts.size > 1
        raise Error.new("CCD component #{id} has multiple atoms but no bonds")
      end

      root = Templates::Builder.guess_root(atom_ts, bond_ts, nil)
      Templates::Residue.new([id], nil, @type, @description, atom_ts, bond_ts, root)
    end

    private def atom_row(name : String) : AtomRow
      @atoms.find(&.name.==(name)) || raise Error.new("Unknown atom #{name} in CCD component")
    end

    private def parse(source : IO) : Nil
      tokens = tokenize(source)
      i = 0
      while i < tokens.size
        token = tokens[i]
        if token == "loop_"
          i = parse_loop(tokens, i + 1)
        elsif token.starts_with?('_')
          value = tokens[i + 1]? || raise Error.new("Missing value for #{token}")
          assign_tag(token, value)
          i += 2
        else
          i += 1
        end
      end
    end

    private def assign_tag(tag : String, value : String) : Nil
      case tag
      when "_chem_comp.id"
        @id = value
      when "_chem_comp.name"
        @description = value
      when "_chem_comp.type"
        @type = residue_type_for(value)
      end
    end

    private def residue_type_for(value : String) : ResidueType
      down = value.downcase
      return ResidueType::Protein if down.includes?("peptide")
      return ResidueType::DNA if down.includes?("dna") || down.includes?("rna")
      return ResidueType::Solvent if down.includes?("water") || down.includes?("solvent")
      ResidueType::Other
    end

    private def parse_loop(tokens : Array(String), i : Int32) : Int32
      columns = [] of String
      while i < tokens.size && tokens[i].starts_with?('_')
        columns << tokens[i]
        i += 1
      end
      return i if columns.empty?

      category = columns[0].lchop('_').split('.', 2)[0]
      rows = [] of Array(String)
      while i < tokens.size && !tokens[i].starts_with?('_') && tokens[i] != "loop_"
        row = Array(String).new(columns.size)
        columns.size.times do
          break if i >= tokens.size || tokens[i].starts_with?('_') || tokens[i] == "loop_"
          row << tokens[i]
          i += 1
        end
        break if row.size < columns.size
        rows << row
      end

      case category
      when "chem_comp_atom"
        parse_atom_rows(columns, rows)
      when "chem_comp_bond"
        parse_bond_rows(columns, rows)
      end
      i
    end

    private def parse_atom_rows(columns : Array(String), rows : Array(Array(String))) : Nil
      name_i = column_index(columns, "atom_id")
      elem_i = column_index(columns, "type_symbol")
      charge_i = column_index?(columns, "charge")
      rows.each do |row|
        symbol = row[elem_i]
        next if symbol == "X" # placeholder / unknown
        @atoms << AtomRow.new(
          row[name_i],
          PeriodicTable[symbol],
          charge_i ? row[charge_i].to_i : 0,
        )
      end
    end

    private def parse_bond_rows(columns : Array(String), rows : Array(Array(String))) : Nil
      lhs_i = column_index(columns, "atom_id_1")
      rhs_i = column_index(columns, "atom_id_2")
      order_i = column_index?(columns, "value_order")
      rows.each do |row|
        @bonds << BondRow.new(
          row[lhs_i],
          row[rhs_i],
          bond_order_for(order_i ? row[order_i] : "SING"),
        )
      end
    end

    private def column_index(columns : Array(String), field : String) : Int32
      column_index?(columns, field) || raise Error.new("CCD loop missing #{field}")
    end

    private def column_index?(columns : Array(String), field : String) : Int32?
      columns.index { |col| col.ends_with?(".#{field}") }
    end

    private def bond_order_for(value : String) : BondOrder
      case value.upcase
      when "SING", "SINGLE" then BondOrder::Single
      when "DOUB", "DOUBLE" then BondOrder::Double
      when "TRIP", "TRIPLE" then BondOrder::Triple
      else                       BondOrder::Single
      end
    end

    # Tokenize a CIF fragment: comments, quoted strings, and bare words.
    private def tokenize(source : IO) : Array(String)
      tokens = [] of String
      source.each_line do |line|
        stripped = line.strip
        next if stripped.empty? || stripped.starts_with?('#')
        next if stripped.starts_with?(';') # skip semicolon text blocks

        i = 0
        while i < stripped.size
          while i < stripped.size && stripped[i].ascii_whitespace?
            i += 1
          end
          break if i >= stripped.size

          case char = stripped[i]
          when '\'', '"'
            i += 1
            start = i
            while i < stripped.size && stripped[i] != char
              i += 1
            end
            tokens << stripped[start, i - start]
            i += 1 if i < stripped.size
          else
            start = i
            while i < stripped.size && !stripped[i].ascii_whitespace?
              i += 1
            end
            tokens << stripped[start, i - start]
          end
        end
      end
      tokens
    end
  end
end
