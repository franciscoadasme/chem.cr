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
#   to `model_Cartn_*` when missing. A block is read as a component
#   only if `_chem_comp.id` is given as a single data item, as entry
#   files also include `_chem_comp_atom` but list `_chem_comp` in a
#   loop.
#
# Structures are built while reading the atom table (`_atom_site` or
# `_chem_comp_atom`). In multi-model entries (several
# `pdbx_PDB_model_num` in one table), each model is returned as soon as
# its rows end, so data items such as `_cell` are only read if they
# precede the atom table, as in files distributed by the wwPDB, and each
# row is expected to fit in a single line.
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
  private enum Keyword
    None
    Tag
    Loop
    Data
    Other
    EOF
  end

  private enum Category
    AtomSite
    ChemComp
  end

  private enum Field
    Unknown
    GroupPDB
    Serial
    Element
    LabelAtomName
    AuthAtomName
    AltLoc
    LabelResName
    AuthResName
    LabelChainId
    AuthChainId
    LabelResNum
    AuthResNum
    InsCode
    X
    Y
    Z
    Occupancy
    TempFactor
    Charge
    Model
    ModelX
    ModelY
    ModelZ
    IdealX
    IdealY
    IdealZ
    AtomName1
    AtomName2
    BondOrder
  end

  private FIELDS = {
    "_atom_site.group_pdb"                     => Field::GroupPDB,
    "_atom_site.id"                            => Field::Serial,
    "_atom_site.type_symbol"                   => Field::Element,
    "_atom_site.label_atom_id"                 => Field::LabelAtomName,
    "_atom_site.auth_atom_id"                  => Field::AuthAtomName,
    "_atom_site.label_alt_id"                  => Field::AltLoc,
    "_atom_site.label_comp_id"                 => Field::LabelResName,
    "_atom_site.auth_comp_id"                  => Field::AuthResName,
    "_atom_site.label_asym_id"                 => Field::LabelChainId,
    "_atom_site.auth_asym_id"                  => Field::AuthChainId,
    "_atom_site.label_seq_id"                  => Field::LabelResNum,
    "_atom_site.auth_seq_id"                   => Field::AuthResNum,
    "_atom_site.pdbx_pdb_ins_code"             => Field::InsCode,
    "_atom_site.cartn_x"                       => Field::X,
    "_atom_site.cartn_y"                       => Field::Y,
    "_atom_site.cartn_z"                       => Field::Z,
    "_atom_site.occupancy"                     => Field::Occupancy,
    "_atom_site.b_iso_or_equiv"                => Field::TempFactor,
    "_atom_site.pdbx_formal_charge"            => Field::Charge,
    "_atom_site.pdbx_pdb_model_num"            => Field::Model,
    "_chem_comp_atom.atom_id"                  => Field::LabelAtomName,
    "_chem_comp_atom.type_symbol"              => Field::Element,
    "_chem_comp_atom.charge"                   => Field::Charge,
    "_chem_comp_atom.model_cartn_x"            => Field::ModelX,
    "_chem_comp_atom.model_cartn_y"            => Field::ModelY,
    "_chem_comp_atom.model_cartn_z"            => Field::ModelZ,
    "_chem_comp_atom.pdbx_model_cartn_x_ideal" => Field::IdealX,
    "_chem_comp_atom.pdbx_model_cartn_y_ideal" => Field::IdealY,
    "_chem_comp_atom.pdbx_model_cartn_z_ideal" => Field::IdealZ,
    "_chem_comp_bond.atom_id_1"                => Field::AtomName1,
    "_chem_comp_bond.atom_id_2"                => Field::AtomName2,
    "_chem_comp_bond.value_order"              => Field::BondOrder,
  }

  private CELL_TAGS = %w(
    _cell.length_a _cell.length_b _cell.length_c
    _cell.angle_alpha _cell.angle_beta _cell.angle_gamma
  )

  # Data items of a block read up to (and including) its atom table
  # header.
  private record Header,
    category : Category,
    fields : Array(Field),
    name : String,
    title : String?,
    cell : Spatial::Parallelepiped?,
    residue_type : ResidueType?

  private record AltLoc, id : Char, resname : String, atoms : Array(Atom) do
    def occupancy : Float64
      atoms.sum(&.occupancy) / atoms.size
    end
  end

  # Yields each structure in *io*.
  #
  # Supports both coordinate mmCIF (`_atom_site`, including multi-model
  # and multi-`data_` blocks) and CCD component mmCIF (`_chem_comp_atom`
  # and `_chem_comp_bond`). Blocks without an atom table are skipped.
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
    pull = PullParser.new(io)
    header = read_header?(pull)
    first_model = true
    while header
      yield read(pull, header, alt_loc, het, first_model)
      # rows left in the atom table belong to the next model
      if header.category.atom_site? && peek_keyword(pull).none?
        first_model = false
      else
        header = read_header?(pull)
        first_model = true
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

  # Returns the structure of the next data block in *io*. For
  # multi-model entries, only the first model is read. Raises
  # `IO::EOFError` if there are no more blocks with an atom table.
  def self.read(
    io : IO,
    alt_loc : Char? = nil,
    het : Bool = true,
  ) : Structure
    pull = PullParser.new(io)
    header = read_header?(pull) || raise IO::EOFError.new
    read(pull, header, alt_loc, het)
  end

  # Returns the structure of the first data block in *path*.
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

  # Reads the structure at the current location, i.e., the rows of the
  # atom table described by *header*. Unless reading a model other than
  # the first one, data items found after the atom table are also read.
  private def self.read(
    pull : PullParser,
    header : Header,
    alt_loc : Char?,
    het : Bool,
    first_model : Bool = true,
  ) : Structure
    case header.category
    in .atom_site? then read_atom_site(pull, header, alt_loc, het, first_model)
    in .chem_comp? then read_chem_comp(pull, header)
    end
  end

  # Advances to the next data block with an atom table and reads its
  # data items up to the atom table header. Returns `nil` at the end of
  # file.
  private def self.read_header?(pull : PullParser) : Header?
    loop do
      case peek_keyword(pull)
      in .eof?  then return
      in .data? then break
      in .none? then skip_value(pull)
      in .tag?, .loop?, .other?
        pull.consume_token
      end
    end
    pull.consume_token
    name = pull.str[5..]

    entry_id = title = residue_type = nil
    cell_params = StaticArray(Float64?, 6).new(nil)
    component = false # entry files list `_chem_comp` in a loop instead
    loop do
      case peek_keyword(pull)
      in .eof?  then return
      in .data? then return read_header?(pull)
      in .none? then skip_value(pull)
      in .other?
        pull.consume_token
      in .tag?
        tag = pull.consume_token.str.downcase
        if i = CELL_TAGS.index(tag)
          cell_params[i] = read_float(pull)
          next
        end
        case tag
        when "_entry.id"                        then entry_id = read_string(pull)
        when "_struct.title", "_chem_comp.name" then title = read_string(pull)
        when "_chem_comp.id"
          name = read_string(pull) || name
          component = true
        when "_chem_comp.type" then residue_type = read_string(pull).try { |str| residue_type(str) }
        else                        skip_value(pull)
        end
      in .loop?
        pull.consume_token
        tags = read_loop_tags(pull)
        first_tag = tags.first? || ""
        category = if first_tag.starts_with?("_atom_site.")
                     Category::AtomSite
                   elsif component && first_tag.starts_with?("_chem_comp_atom.")
                     Category::ChemComp
                   end
        unless category
          skip_loop_rows(pull)
          next
        end

        fields = tags.map { |tag| FIELDS[tag]? || Field::Unknown }
        return Header.new(category, fields, name, title || entry_id, cell(cell_params), residue_type)
      end
    end
  end

  private def self.read_atom_site(
    pull : PullParser,
    header : Header,
    alt_loc : Char?,
    het : Bool,
    first_model : Bool,
  ) : Structure
    struc = Structure.new
    header.title.try { |title| struc.title = title }
    header.cell.try { |cell| struc.cell = cell }
    alt_locs = Hash(Residue, Array(AltLoc)).new { |hash, key| hash[key] = Array(AltLoc).new(4) }

    model = nil
    row_count = 0
    next_model = false
    while peek_keyword(pull).none?
      row_line = pull.line
      row_offset = cursor_offset(pull)

      hetatm = false
      serial = element = name = auth_name = alt_char = nil
      resname = auth_resname = chid = auth_chid = nil
      resnum = auth_resnum = inscode = nil
      x = y = z = nil
      occupancy = temp_factor = charge = row_model = nil
      header.fields.each do |field|
        case field
        when .group_pdb?       then hetatm = read_string(pull) == "HETATM"
        when .serial?          then serial = read_int(pull)
        when .element?         then element = read_element(pull)
        when .label_atom_name? then name = read_string(pull)
        when .auth_atom_name?  then auth_name = read_string(pull)
        when .alt_loc?         then alt_char = read_char(pull)
        when .label_res_name?  then resname = read_string(pull)
        when .auth_res_name?   then auth_resname = read_string(pull)
        when .label_chain_id?  then chid = read_char(pull)
        when .auth_chain_id?   then auth_chid = read_char(pull)
        when .label_res_num?   then resnum = read_int(pull)
        when .auth_res_num?    then auth_resnum = read_int(pull)
        when .ins_code?        then inscode = read_char(pull)
        when .x?               then x = read_float(pull)
        when .y?               then y = read_float(pull)
        when .z?               then z = read_float(pull)
        when .occupancy?       then occupancy = read_float(pull)
        when .temp_factor?     then temp_factor = read_float(pull)
        when .charge?          then charge = read_int(pull)
        when .model?           then row_model = read_int(pull)
        else                        skip_value(pull)
        end
      end

      row_model ||= 1
      model ||= row_model
      if row_model != model
        pull.error("Multi-line atom site row") unless pull.line.same?(row_line)
        pull.at(row_offset, 0)
        next_model = true
        break
      end
      row_count += 1

      next if hetatm && !het
      occupancy ||= 1.0
      next if alt_loc && alt_char && alt_char != alt_loc && occupancy < 1

      element = element || pull.error("Missing element")
      name = auth_name || name || pull.error("Missing atom name")
      resname = auth_resname || resname || pull.error("Missing residue name")
      chid = auth_chid || chid
      chid = 'A' unless chid && chid.alphanumeric?
      resnum = auth_resnum || resnum || 1
      pos = Spatial::Vec3.new(
        x || pull.error("Missing x coordinate"),
        y || pull.error("Missing y coordinate"),
        z || pull.error("Missing z coordinate"),
      )

      chain = struc.dig?(chid) || Chain.new(struc, chid)
      residue = chain.dig?(resnum, inscode) || Residue.new(chain, resnum, inscode, resname)
      atom = Atom.new(
        residue,
        name,
        pos,
        element: element,
        number: serial || row_count,
        formal_charge: charge || 0,
        occupancy: occupancy,
        temperature_factor: temp_factor || 0.0,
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
        loc.atoms.each(&.delete) unless loc == kept
      end
      residue.name = kept.resname
      residue.reset_cache
    end

    # earlier models were already returned without later data items
    read_rest_of_block(pull, struc) { } if first_model && !next_model

    struc.apply_templates
    struc.guess_unknown_residue_types
    struc
  end

  # Reads the component atoms followed by the bonds found in the rest of
  # the block.
  private def self.read_chem_comp(pull : PullParser, header : Header) : Structure
    struc = Structure.new
    header.title.try { |title| struc.title = title }
    residue = Residue.new(Chain.new(struc, 'A'), 1, nil, header.name)
    header.residue_type.try { |type| residue.type = type }

    while peek_keyword(pull).none?
      element = name = charge = nil
      mx = my = mz = ix = iy = iz = nil
      header.fields.each do |field|
        case field
        when .element?         then element = read_element(pull)
        when .label_atom_name? then name = read_string(pull)
        when .charge?          then charge = read_int(pull)
        when .model_x?         then mx = read_float(pull)
        when .model_y?         then my = read_float(pull)
        when .model_z?         then mz = read_float(pull)
        when .ideal_x?         then ix = read_float(pull)
        when .ideal_y?         then iy = read_float(pull)
        when .ideal_z?         then iz = read_float(pull)
        else                        skip_value(pull)
        end
      end
      next unless element # unknown element (X)

      pos = if ix && iy && iz
              Spatial::Vec3.new(ix, iy, iz)
            elsif mx && my && mz
              Spatial::Vec3.new(mx, my, mz)
            else
              Spatial::Vec3.zero
            end
      Atom.new(
        residue,
        name || pull.error("Missing atom name"),
        pos,
        element: element,
        number: residue.atoms.size + 1,
        formal_charge: charge || 0,
      )
    end

    read_rest_of_block(pull, struc) do |tags|
      if tags.first?.try(&.starts_with?("_chem_comp_bond."))
        read_bonds(pull, residue, tags.map { |tag| FIELDS[tag]? || Field::Unknown })
      end
    end

    struc
  end

  # Reads the data items left in the current block, setting the title and
  # cell of *struc* if missing. Yields the tags of each loop, whose rows
  # are skipped unless read by the block.
  private def self.read_rest_of_block(
    pull : PullParser,
    struc : Structure,
    & : Array(String) ->
  ) : Nil
    title = entry_id = nil
    cell_params = StaticArray(Float64?, 6).new(nil)
    loop do
      case peek_keyword(pull)
      in .data?, .eof? then break
      in .none?        then skip_value(pull)
      in .other?
        pull.consume_token
      in .tag?
        tag = pull.consume_token.str.downcase
        if i = CELL_TAGS.index(tag)
          cell_params[i] = read_float(pull)
        else
          case tag
          when "_struct.title" then title = read_string(pull)
          when "_entry.id"     then entry_id = read_string(pull)
          else                      skip_value(pull)
          end
        end
      in .loop?
        pull.consume_token
        yield read_loop_tags(pull)
        skip_loop_rows(pull)
      end
    end

    if struc.title.empty?
      (title || entry_id).try { |str| struc.title = str }
    end
    if !struc.cell? && (cell = cell(cell_params))
      struc.cell = cell
    end
  end

  private def self.cell(params : StaticArray(Float64?, 6)) : Spatial::Parallelepiped?
    a, b, c, alpha, beta, gamma = params
    if a && b && c && alpha && beta && gamma
      Spatial::Parallelepiped.new({a, b, c}, {alpha, beta, gamma})
    end
  end

  private def self.read_bonds(pull : PullParser, residue : Residue, fields : Array(Field)) : Nil
    while peek_keyword(pull).none?
      lhs = rhs = nil
      order = BondOrder::Single
      fields.each do |field|
        case field
        when .atom_name1? then lhs = read_string(pull).try { |name| residue.dig?(name) }
        when .atom_name2? then rhs = read_string(pull).try { |name| residue.dig?(name) }
        when .bond_order? then order = bond_order(read_string(pull))
        else                   skip_value(pull)
        end
      end
      lhs.bonds.add(rhs, order) if lhs && rhs
    end
  end

  private def self.read_loop_tags(pull : PullParser) : Array(String)
    tags = [] of String
    while peek_keyword(pull).tag?
      tags << pull.consume_token.str.downcase
    end
    tags
  end

  private def self.skip_loop_rows(pull : PullParser) : Nil
    while peek_keyword(pull).none?
      skip_value(pull)
    end
  end

  private def self.residue_type(value : String) : ResidueType
    down = value.downcase
    if down.includes?("peptide")
      ResidueType::Protein
    elsif down.includes?("dna") || down.includes?("rna")
      ResidueType::DNA
    elsif down.includes?("water") || down.includes?("solvent")
      ResidueType::Solvent
    else
      ResidueType::Other
    end
  end

  private def self.bond_order(value : String?) : BondOrder
    case value.try(&.upcase)
    when "DOUB", "DOUBLE" then BondOrder::Double
    when "TRIP", "TRIPLE" then BondOrder::Triple
    else                       BondOrder::Single
    end
  end

  # Returns the kind of the next token without consuming it.
  private def self.peek_keyword(pull : PullParser) : Keyword
    skip_whitespace_and_comments(pull)
    return Keyword::EOF if pull.eof?
    case pull.peek
    when '_'
      Keyword::Tag
    when 'd', 'D', 'l', 'L', 's', 'S', 'g', 'G'
      offset = cursor_offset(pull)
      bytes = pull.consume_token.token.not_nil!
      word = String.new(bytes[0, Math.min(bytes.size, 7)]).downcase
      pull.at(offset, 0)
      if word.starts_with?("data_")
        Keyword::Data
      elsif word == "loop_" && bytes.size == 5
        Keyword::Loop
      elsif word.starts_with?("save_") || (word == "global_" && bytes.size == 7) || (word == "stop_" && bytes.size == 5)
        Keyword::Other
      else
        Keyword::None
      end
    else
      Keyword::None
    end
  end

  # Returns the byte offset of the cursor within the current line.
  private def self.cursor_offset(pull : PullParser) : Int32
    line = pull.line.not_nil!
    bytes = pull.consume(1).token.not_nil!
    offset = (bytes.to_unsafe - line.to_unsafe).to_i
    pull.at(offset, 0)
    offset
  end

  private def self.skip_whitespace_and_comments(pull : PullParser) : Nil
    loop do
      return if pull.eof?
      pull.skip_whitespace
      case pull.peek
      when nil, '#' then pull.consume_line
      else               return
      end
    end
  end

  # Reads the next value. Bare values are left as the current token and
  # `nil` is returned, otherwise the (unquoted) text is returned.
  private def self.next_value(pull : PullParser) : String?
    skip_whitespace_and_comments(pull)
    pull.error("Unexpected end of file") if pull.eof?
    case quote = pull.peek
    when '\'', '"'
      quote = quote.not_nil!
      pull.consume(1)
      after_quote = false
      pull.consume do |char|
        next false if after_quote && char.ascii_whitespace?
        after_quote = char == quote
        true
      end
      str = pull.str? || pull.error("Unterminated quoted value")
      str.ends_with?(quote) ? str[...-1] : pull.error("Unterminated quoted value")
    when ';'
      offset = cursor_offset(pull)
      text = pull.consume(&.ascii_whitespace?.!).str
      return text unless offset == 0
      text = String.build do |io|
        io << text[1..] << pull.rest_of_line << '\n'
        loop do
          line = pull.consume_line.line || pull.error("Unterminated text field")
          break if line.starts_with?(';')
          io << line << '\n'
        end
      end
      pull.consume(1)
      text.strip
    else
      pull.consume_token
      nil
    end
  end

  private def self.skip_value(pull : PullParser) : Nil
    next_value(pull)
  end

  private def self.missing_token?(pull : PullParser) : Bool
    return true unless bytes = pull.token
    bytes.size == 1 && (bytes[0] === '?' || bytes[0] === '.')
  end

  private def self.read_string(pull : PullParser) : String?
    if text = next_value(pull)
      text
    elsif !missing_token?(pull)
      pull.str
    end
  end

  private def self.read_char(pull : PullParser) : Char?
    if text = next_value(pull)
      text[0]?
    elsif !missing_token?(pull)
      pull.char
    end
  end

  private def self.read_int(pull : PullParser) : Int32?
    if text = next_value(pull)
      text.to_i?
    elsif !missing_token?(pull)
      pull.int?
    end
  end

  private def self.read_float(pull : PullParser) : Float64?
    if text = next_value(pull)
      text.to_f?
    elsif !missing_token?(pull)
      pull.float?
    end
  end

  # Returns `nil` for the unknown element (X).
  private def self.read_element(pull : PullParser) : Element?
    case symbol = read_string(pull)
    when nil, "X" then nil
    when "D"      then PeriodicTable::H
    else               PeriodicTable[symbol]? || pull.error("Unknown element #{symbol.inspect}")
    end
  end
end
