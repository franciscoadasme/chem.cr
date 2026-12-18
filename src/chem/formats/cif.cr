# Reads structures in the Crystallographic Information File (CIF) and
# Macromolecular Crystallographic Information File (PDBx/mmCIF) formats.
#
# CIF is a STAR-based text format organized into `data_` blocks
# containing `_category.item value` pairs and tabular `loop_` sections.
#
# ### Supported versions and dialects
#
# * **CIF 1.1 / PDBx/mmCIF (v5)** coordinate files (`_atom_site`,
#   `_cell`, `_struct.title`, `_entry.id`), including multi-model
#   entries (`pdbx_PDB_model_num`) and multi-`data_` files.
# * **wwPDB Chemical Component Dictionary (CCD)** component files
#   (`_chem_comp`, `_chem_comp_atom`, `_chem_comp_bond`). Idealized
#   coordinates (`pdbx_model_Cartn_*_ideal`) are preferred, falling back
#   to `model_Cartn_*` when missing.
#
# CIF 2.0 extensions (e.g., triple-quoted strings, list/table values)
# are not supported.
#
# ### References
#
# * [IUCr CIF 1.1 Specification](https://www.iucr.org/resources/cif/spec/version1.1/cifsyntax)
# * [PDBx/mmCIF Dictionary Resources](https://mmcif.wwpdb.org/)
# * [wwPDB Chemical Component Dictionary](https://www.wwpdb.org/data/ccd)
@[Chem::RegisterFormat(ext: %w(.cif .mmcif))]
module Chem::CIF
  private record AltLoc, id : Char, resname : String, atoms : Array(Atom) do
    def occupancy : Float64
      atoms.sum(&.occupancy) / atoms.size
    end
  end

  # Yields each structure in *io*.
  #
  # Supports both coordinate mmCIF (`_atom_site`, including multi-model
  # and multi-`data_` blocks) and CCD component mmCIF (`_chem_comp_atom`
  # and `_chem_comp_bond`).
  #
  # For coordinate mmCIF, HET atoms can be excluded by setting *het* to
  # `false`, and only the most populated alternate location is kept
  # unless *alt_loc* is set.
  def self.each(
    io : IO,
    alt_loc : Char? = nil,
    het : Bool = true,
    & : Structure ->
  ) : Nil
    each_data_block(io) do |block_name, tags, loops|
      if atom_site = loops["atom_site"]?
        read_atom_site(tags, atom_site, alt_loc: alt_loc, het: het) do |struc|
          yield struc
        end
      elsif comp_atoms = loops["chem_comp_atom"]?
        yield read_chem_comp(block_name, tags, comp_atoms, loops["chem_comp_bond"]?)
      end
    end
  end

  # Yields each structure in *path*.
  def self.each(
    path : Path | String,
    alt_loc : Char? = nil,
    het : Bool = true,
    & : Structure ->
  ) : Nil
    File.open(path, "r") do |io|
      each(io, alt_loc: alt_loc, het: het) { |struc| yield struc }
    end
  end

  # Returns the first structure in *io*. Raises `IO::EOFError` if *io*
  # contains no structure.
  def self.read(
    io : IO,
    alt_loc : Char? = nil,
    het : Bool = true,
  ) : Structure
    each(io, alt_loc: alt_loc, het: het) do |struc|
      return struc
    end
    raise IO::EOFError.new
  end

  # Returns the first structure in *path*.
  def self.read(
    path : Path | String,
    alt_loc : Char? = nil,
    het : Bool = true,
  ) : Structure
    File.open(path, "r") do |io|
      read(io, alt_loc: alt_loc, het: het)
    end
  end

  # Returns all structures in *io*.
  def self.read_all(
    io : IO,
    alt_loc : Char? = nil,
    het : Bool = true,
  ) : Array(Structure)
    ary = [] of Structure
    each(io, alt_loc: alt_loc, het: het) { |struc| ary << struc }
    ary
  end

  # Returns all structures in *path*.
  def self.read_all(
    path : Path | String,
    alt_loc : Char? = nil,
    het : Bool = true,
  ) : Array(Structure)
    File.open(path, "r") do |io|
      read_all(io, alt_loc: alt_loc, het: het)
    end
  end

  private def self.read_atom_site(
    tags : Hash(String, String),
    table : {Array(String), Array(Array(String))},
    alt_loc : Char?,
    het : Bool,
    & : Structure ->
  ) : Nil
    cols, rows = table
    group_i = col?(cols, "group_PDB")
    id_i = col?(cols, "id")
    elem_i = col(cols, "type_symbol")
    atom_i = col?(cols, "auth_atom_id") || col(cols, "label_atom_id")
    alt_i = col?(cols, "label_alt_id")
    comp_i = col?(cols, "auth_comp_id") || col(cols, "label_comp_id")
    chain_i = col?(cols, "auth_asym_id") || col(cols, "label_asym_id")
    seq_i = col?(cols, "auth_seq_id") || col?(cols, "label_seq_id")
    ins_i = col?(cols, "pdbx_PDB_ins_code")
    x_i = col(cols, "Cartn_x")
    y_i = col(cols, "Cartn_y")
    z_i = col(cols, "Cartn_z")
    occ_i = col?(cols, "occupancy")
    bfac_i = col?(cols, "B_iso_or_equiv")
    chg_i = col?(cols, "pdbx_formal_charge")
    model_i = col?(cols, "pdbx_PDB_model_num")

    title = tags["_struct.title"]? || tags["_entry.id"]?
    cell = parse_cell(tags)

    models = Hash(String, Array(Array(String))).new { |h, k| h[k] = [] of Array(String) }
    rows.each do |row|
      model_key = model_i ? row[model_i] : "1"
      models[model_key] << row
    end

    models.each_value do |model_rows|
      struc = Structure.new
      struc.title = title if title && !missing?(title)
      struc.cell = cell if cell

      alt_locs = Hash(Residue, Array(AltLoc)).new do |h, k|
        h[k] = Array(AltLoc).new(4)
      end

      model_rows.each_with_index do |row, idx|
        if !het && group_i && row[group_i] == "HETATM"
          next
        end

        alt_char = alt_i ? cif_char(row[alt_i]) : nil
        occupancy = occ_i ? (cif_float(row[occ_i]) || 1.0) : 1.0
        next if alt_loc && alt_char && alt_char != alt_loc && occupancy < 1

        symbol = row[elem_i]
        ele = symbol == "D" ? PeriodicTable::H : (PeriodicTable[symbol]? || raise ParseException.new("Unknown element #{symbol.inspect}"))

        chid_str = row[chain_i]
        chid = (!missing?(chid_str) && !chid_str.empty?) ? chid_str[0] : 'A'
        chain = struc.dig?(chid) || Chain.new(struc, chid)

        resnum = seq_i ? (cif_int(row[seq_i]) || 1) : 1
        inscode = ins_i ? cif_char(row[ins_i]) : nil
        resname = row[comp_i]
        residue = chain.dig?(resnum, inscode) || Residue.new(chain, resnum, inscode, resname)

        pos = Spatial::Vec3.new(
          row[x_i].to_f,
          row[y_i].to_f,
          row[z_i].to_f,
        )
        atom_num = id_i ? (cif_int(row[id_i]) || (idx + 1)) : (idx + 1)
        charge = chg_i ? (cif_int(row[chg_i]) || 0) : 0
        bfac = bfac_i ? (cif_float(row[bfac_i]) || 0.0) : 0.0

        atom = Atom.new(
          residue,
          row[atom_i],
          pos,
          element: ele,
          number: atom_num,
          formal_charge: charge,
          occupancy: occupancy,
          temperature_factor: bfac,
        )

        if !alt_loc && alt_char
          loc = alt_locs[residue].find(&.id.==(alt_char))
          unless loc
            loc = AltLoc.new(alt_char, resname, [] of Atom)
            alt_locs[residue] << loc
          end
          loc.atoms << atom
        end
      end

      alt_locs.each do |residue, locs|
        kept = locs.max_by(&.occupancy)
        locs.each do |loc|
          next if loc == kept
          loc.atoms.each(&.delete)
        end
        residue.name = kept.resname
        residue.reset_cache
      end

      struc.apply_templates
      struc.guess_unknown_residue_types
      yield struc
    end
  end

  private def self.read_chem_comp(
    block_name : String,
    tags : Hash(String, String),
    atom_table : {Array(String), Array(Array(String))},
    bond_table : {Array(String), Array(Array(String))}?,
  ) : Structure
    cols, rows = atom_table
    name_i = col(cols, "atom_id")
    elem_i = col(cols, "type_symbol")
    chg_i = col?(cols, "charge")

    ix_i = col?(cols, "pdbx_model_Cartn_x_ideal")
    iy_i = col?(cols, "pdbx_model_Cartn_y_ideal")
    iz_i = col?(cols, "pdbx_model_Cartn_z_ideal")
    mx_i = col?(cols, "model_Cartn_x")
    my_i = col?(cols, "model_Cartn_y")
    mz_i = col?(cols, "model_Cartn_z")

    comp_id = tags["_chem_comp.id"]? || block_name
    struc = Structure.new
    if title = tags["_chem_comp.name"]?
      struc.title = title unless missing?(title)
    end

    chain = Chain.new(struc, 'A')
    residue = Residue.new(chain, 1, nil, comp_id)
    if type_str = tags["_chem_comp.type"]?
      residue.type = chem_comp_residue_type(type_str)
    end

    atoms_by_name = {} of String => Atom
    rows.each_with_index do |row, idx|
      symbol = row[elem_i]
      next if symbol == "X"
      ele = symbol == "D" ? PeriodicTable::H : (PeriodicTable[symbol]? || raise ParseException.new("Unknown element #{symbol.inspect}"))
      charge = chg_i ? (cif_int(row[chg_i]) || 0) : 0
      pos = chem_comp_coords(row, ix_i, iy_i, iz_i, mx_i, my_i, mz_i)
      atom = Atom.new(
        residue,
        row[name_i],
        pos,
        element: ele,
        number: idx + 1,
        formal_charge: charge,
      )
      atoms_by_name[atom.name] = atom
    end

    if bond_table
      bcols, brows = bond_table
      lhs_i = col(bcols, "atom_id_1")
      rhs_i = col(bcols, "atom_id_2")
      ord_i = col?(bcols, "value_order")
      brows.each do |row|
        lhs = atoms_by_name[row[lhs_i]]?
        rhs = atoms_by_name[row[rhs_i]]?
        next unless lhs && rhs
        order = ord_i ? chem_comp_bond_order(row[ord_i]) : BondOrder::Single
        lhs.bonds.add(rhs, order)
      end
    end

    struc
  end

  private def self.chem_comp_coords(
    row : Array(String),
    ix : Int32?, iy : Int32?, iz : Int32?,
    mx : Int32?, my : Int32?, mz : Int32?,
  ) : Spatial::Vec3
    if ix && iy && iz
      x, y, z = cif_float(row[ix]), cif_float(row[iy]), cif_float(row[iz])
      return Spatial::Vec3.new(x, y, z) if x && y && z
    end
    if mx && my && mz
      x, y, z = cif_float(row[mx]), cif_float(row[my]), cif_float(row[mz])
      return Spatial::Vec3.new(x, y, z) if x && y && z
    end
    Spatial::Vec3.zero
  end

  private def self.chem_comp_residue_type(value : String) : ResidueType
    down = value.downcase
    return ResidueType::Protein if down.includes?("peptide")
    return ResidueType::DNA if down.includes?("dna") || down.includes?("rna")
    return ResidueType::Solvent if down.includes?("water") || down.includes?("solvent")
    ResidueType::Other
  end

  private def self.chem_comp_bond_order(value : String) : BondOrder
    case value.upcase
    when "SING", "SINGLE" then BondOrder::Single
    when "DOUB", "DOUBLE" then BondOrder::Double
    when "TRIP", "TRIPLE" then BondOrder::Triple
    else                       BondOrder::Single
    end
  end

  private def self.parse_cell(tags : Hash(String, String)) : Spatial::Parallelepiped?
    a = tags["_cell.length_a"]?.try { |v| cif_float(v) }
    b = tags["_cell.length_b"]?.try { |v| cif_float(v) }
    c = tags["_cell.length_c"]?.try { |v| cif_float(v) }
    alpha = tags["_cell.angle_alpha"]?.try { |v| cif_float(v) }
    beta = tags["_cell.angle_beta"]?.try { |v| cif_float(v) }
    gamma = tags["_cell.angle_gamma"]?.try { |v| cif_float(v) }
    return nil unless a && b && c && alpha && beta && gamma
    Spatial::Parallelepiped.new({a, b, c}, {alpha, beta, gamma})
  end

  private def self.each_data_block(
    io : IO,
    & : String, Hash(String, String), Hash(String, {Array(String), Array(Array(String))}) ->
  ) : Nil
    current_name : String? = nil
    block_io = IO::Memory.new

    io.each_line do |line|
      if line.starts_with?("data_")
        if name = current_name
          block_io.rewind
          tags, loops = parse_block(block_io)
          yield name, tags, loops
        end
        current_name = line[5..].strip
        block_io.clear
      elsif current_name
        block_io.puts line
      end
    end

    if name = current_name
      block_io.rewind
      tags, loops = parse_block(block_io)
      yield name, tags, loops
    end
  end

  private def self.parse_block(
    io : IO,
  ) : {Hash(String, String), Hash(String, {Array(String), Array(Array(String))})}
    tokens = tokenize(io)
    tags = {} of String => String
    loops = {} of String => {Array(String), Array(Array(String))}

    i = 0
    while i < tokens.size
      token = tokens[i]
      if token == "loop_"
        i += 1
        cols = [] of String
        while i < tokens.size && tokens[i].starts_with?('_')
          cols << tokens[i]
          i += 1
        end
        next if cols.empty?

        category = cols[0].lchop('_').split('.', 2)[0]
        rows = [] of Array(String)
        while i < tokens.size && !tokens[i].starts_with?('_') && tokens[i] != "loop_"
          row = Array(String).new(cols.size)
          cols.size.times do
            break if i >= tokens.size || tokens[i].starts_with?('_') || tokens[i] == "loop_"
            row << tokens[i]
            i += 1
          end
          break if row.size < cols.size
          rows << row
        end
        loops[category] = {cols, rows}
      elsif token.starts_with?('_')
        if val = tokens[i + 1]?
          tags[token] = val
        end
        i += 2
      else
        i += 1
      end
    end

    {tags, loops}
  end

  private def self.tokenize(io : IO) : Array(String)
    tokens = [] of String
    in_semicolon = false
    semicolon_buf = IO::Memory.new

    io.each_line do |line|
      if in_semicolon
        if line.starts_with?(';')
          tokens << semicolon_buf.to_s.strip
          semicolon_buf.clear
          in_semicolon = false
        else
          semicolon_buf.puts line
        end
        next
      end

      if line.starts_with?(';')
        in_semicolon = true
        rest = line[1..]
        semicolon_buf.puts rest unless rest.empty?
        next
      end

      stripped = line.strip
      next if stripped.empty? || stripped.starts_with?('#')

      i = 0
      while i < stripped.size
        while i < stripped.size && stripped[i].ascii_whitespace?
          i += 1
        end
        break if i >= stripped.size
        break if stripped[i] == '#'

        case char = stripped[i]
        when '\'', '"'
          i += 1
          start = i
          while i < stripped.size && !(stripped[i] == char && (i + 1 == stripped.size || stripped[i + 1].ascii_whitespace?))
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

  private def self.col(columns : Array(String), field : String) : Int32
    col?(columns, field) || raise ParseException.new("CIF loop missing #{field}")
  end

  private def self.col?(columns : Array(String), field : String) : Int32?
    columns.index { |c| c.ends_with?(".#{field}") }
  end

  private def self.missing?(value : String) : Bool
    value == "?" || value == "."
  end

  private def self.cif_char(value : String) : Char?
    return nil if missing?(value) || value.empty?
    value[0]
  end

  private def self.cif_int(value : String) : Int32?
    return nil if missing?(value)
    value.to_i?
  end

  private def self.cif_float(value : String) : Float64?
    return nil if missing?(value)
    value.to_f?
  end
end
