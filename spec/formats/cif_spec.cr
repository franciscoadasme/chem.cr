require "../spec_helper"

describe Chem::CIF do
  describe ".read" do
    it "parses a coordinate mmCIF with _atom_site and _cell" do
      cif = <<-CIF
        data_TEST
        _entry.id TEST
        _struct.title 'Minimal coordinate mmCIF'
        _cell.length_a 10.0
        _cell.length_b 20.0
        _cell.length_c 30.0
        _cell.angle_alpha 90.0
        _cell.angle_beta 90.0
        _cell.angle_gamma 90.0
        loop_
        _atom_site.group_PDB
        _atom_site.id
        _atom_site.type_symbol
        _atom_site.label_atom_id
        _atom_site.label_alt_id
        _atom_site.label_comp_id
        _atom_site.auth_asym_id
        _atom_site.auth_seq_id
        _atom_site.pdbx_PDB_ins_code
        _atom_site.Cartn_x
        _atom_site.Cartn_y
        _atom_site.Cartn_z
        _atom_site.occupancy
        _atom_site.B_iso_or_equiv
        _atom_site.pdbx_formal_charge
        _atom_site.pdbx_PDB_model_num
        ATOM   1 N  N  . ALA A 1 ? 0.0 0.0 0.0 1.00 12.5 ? 1
        ATOM   2 C  CA . ALA A 1 ? 1.4 0.0 0.0 1.00 13.0 ? 1
        HETATM 3 O  O  . HOH A 2 ? 5.0 5.0 5.0 1.00 20.0 ? 1
        CIF

      st = Chem::CIF.read(IO::Memory.new(cif))
      st.title.should eq "Minimal coordinate mmCIF"
      st.cell.should_not be_nil
      st.cell.not_nil!.size.should eq Chem::Spatial::Size3.new(10, 20, 30)
      st.atoms.size.should eq 3
      st.dig('A', 1)["N"].pos.should eq vec3(0, 0, 0)
      st.dig('A', 1)["CA"].temperature_factor.should eq 13.0
      st.dig('A', 2).name.should eq "HOH"

      no_het = Chem::CIF.read(IO::Memory.new(cif), het: false)
      no_het.atoms.size.should eq 2
    end

    it "handles alternate locations (most populated by default, or explicit alt_loc)" do
      cif = <<-CIF
        data_ALT
        loop_
        _atom_site.group_PDB
        _atom_site.id
        _atom_site.type_symbol
        _atom_site.label_atom_id
        _atom_site.label_alt_id
        _atom_site.label_comp_id
        _atom_site.auth_asym_id
        _atom_site.auth_seq_id
        _atom_site.Cartn_x
        _atom_site.Cartn_y
        _atom_site.Cartn_z
        _atom_site.occupancy
        ATOM 1 C CA . ALA A 1 0.0 0.0 0.0 1.0
        ATOM 2 C CB A ALA A 1 1.0 0.0 0.0 0.7
        ATOM 3 C CB B ALA A 1 2.0 0.0 0.0 0.3
        CIF

      st_default = Chem::CIF.read(IO::Memory.new(cif))
      st_default.atoms.size.should eq 2
      st_default.dig('A', 1)["CB"].pos.should eq vec3(1, 0, 0)

      st_b = Chem::CIF.read(IO::Memory.new(cif), alt_loc: 'B')
      st_b.atoms.size.should eq 2
      st_b.dig('A', 1)["CB"].pos.should eq vec3(2, 0, 0)
    end

    it "parses a CCD component mmCIF, preferring ideal coordinates over model coordinates" do
      cif = <<-CIF
        data_FX1
        _chem_comp.id FX1
        _chem_comp.name 'Fake ligand'
        _chem_comp.type non-polymer
        loop_
        _chem_comp_atom.comp_id
        _chem_comp_atom.atom_id
        _chem_comp_atom.type_symbol
        _chem_comp_atom.charge
        _chem_comp_atom.model_Cartn_x
        _chem_comp_atom.model_Cartn_y
        _chem_comp_atom.model_Cartn_z
        _chem_comp_atom.pdbx_model_Cartn_x_ideal
        _chem_comp_atom.pdbx_model_Cartn_y_ideal
        _chem_comp_atom.pdbx_model_Cartn_z_ideal
        FX1 C1 C  0 10.0 20.0 30.0  1.0  2.0  3.0
        FX1 O1 O -1 11.0 20.0 30.0  ?    ?    ?
        FX1 N1 N  0  ?    ?    ?    ?    ?    ?
        loop_
        _chem_comp_bond.comp_id
        _chem_comp_bond.atom_id_1
        _chem_comp_bond.atom_id_2
        _chem_comp_bond.value_order
        FX1 C1 O1 DOUB
        FX1 C1 N1 SING
        CIF

      st = Chem::CIF.read(IO::Memory.new(cif))
      st.title.should eq "Fake ligand"
      res = st.dig('A', 1)
      res.name.should eq "FX1"
      res["C1"].pos.should eq vec3(1, 2, 3)
      res["O1"].pos.should eq vec3(11, 20, 30)
      res["O1"].formal_charge.should eq -1
      res["N1"].pos.should eq vec3(0, 0, 0)
      res["C1"].bonds[res["O1"]].order.double?.should be_true
      res["C1"].bonds[res["N1"]].order.single?.should be_true
    end

    it "handles text fields, quoted values, comments and unrelated loops" do
      cif = <<-CIF
        # leading comment
        data_TOKENS
        _struct.title
        ;A title spanning
        two lines
        ;
        loop_
        _audit_author.name
        _audit_author.pdbx_ordinal
        'O'Neil, A.' 1
        "Smith, B." 2
        loop_
        _atom_site.group_PDB
        _atom_site.type_symbol
        _atom_site.label_atom_id
        _atom_site.label_comp_id
        _atom_site.auth_asym_id
        _atom_site.auth_seq_id
        _atom_site.Cartn_x
        _atom_site.Cartn_y
        _atom_site.Cartn_z
        ATOM C "C1'" DA A 1 1.0 2.0 3.0 # trailing comment
        ATOM N 'N9' DA A 1 4.0 5.0 6.0
        #
        loop_
        _pdbx_poly_seq_scheme.asym_id
        A
        CIF

      st = Chem::CIF.read(IO::Memory.new(cif))
      st.title.should eq "A title spanning\ntwo lines"
      st.atoms.map(&.name).should eq ["C1'", "N9"]
      st.atoms[1].pos.should eq vec3(4, 5, 6)
    end

    it "reads _atom_site in entry files listing _chem_comp_atom" do
      cif = <<-CIF
        data_ENTRY
        loop_
        _chem_comp.id
        _chem_comp.type
        ALA 'L-peptide linking'
        loop_
        _chem_comp_atom.comp_id
        _chem_comp_atom.atom_id
        _chem_comp_atom.type_symbol
        ALA CA C
        loop_
        _atom_site.type_symbol
        _atom_site.label_atom_id
        _atom_site.label_comp_id
        _atom_site.auth_asym_id
        _atom_site.auth_seq_id
        _atom_site.Cartn_x
        _atom_site.Cartn_y
        _atom_site.Cartn_z
        C CA ALA A 7 1.0 2.0 3.0
        CIF

      st = Chem::CIF.read(IO::Memory.new(cif))
      st.residues.map(&.number).should eq [7]
      st.atoms[0].pos.should eq vec3(1, 2, 3)
    end

    it "reads data items after the atom table" do
      cif = <<-CIF
        data_TRAILING
        loop_
        _atom_site.type_symbol
        _atom_site.label_atom_id
        _atom_site.label_comp_id
        _atom_site.auth_asym_id
        _atom_site.auth_seq_id
        _atom_site.Cartn_x
        _atom_site.Cartn_y
        _atom_site.Cartn_z
        C CA ALA A 1 0.0 0.0 0.0
        _struct.title 'Title after atoms'
        _cell.length_a 10.0
        _cell.length_b 20.0
        _cell.length_c 30.0
        _cell.angle_alpha 90.0
        _cell.angle_beta 90.0
        _cell.angle_gamma 90.0
        CIF

      st = Chem::CIF.read(IO::Memory.new(cif))
      st.title.should eq "Title after atoms"
      st.cell.size.should eq Chem::Spatial::Size3.new(10, 20, 30)
    end

    it "reads the first model only" do
      cif = <<-CIF
        data_MODELS
        loop_
        _atom_site.type_symbol
        _atom_site.label_atom_id
        _atom_site.label_comp_id
        _atom_site.auth_asym_id
        _atom_site.auth_seq_id
        _atom_site.Cartn_x
        _atom_site.Cartn_y
        _atom_site.Cartn_z
        _atom_site.pdbx_PDB_model_num
        C CA ALA A 1 0.0 0.0 0.0 1
        C CA ALA A 1 1.0 2.0 3.0 2
        CIF

      st = Chem::CIF.read(IO::Memory.new(cif))
      st.atoms.size.should eq 1
      st.atoms[0].pos.should eq vec3(0, 0, 0)
    end

    it "works via Structure.read and Structure.from_cif with a file path" do
      cif = <<-CIF
        data_A1
        _chem_comp.id A1
        loop_
        _chem_comp_atom.atom_id
        _chem_comp_atom.type_symbol
        NA NA
        CIF

      File.tempfile("chem_cif", ".cif") do |file|
        file.print(cif)
        file.flush
        st = Chem::Structure.read(file.path)
        st.residues[0].name.should eq "A1"
        Chem::Structure.from_cif(file.path).residues[0].name.should eq "A1"
      end
    end
  end

  describe ".read_all" do
    it "reads multiple models" do
      cif = <<-CIF
        data_MODELS
        loop_
        _atom_site.group_PDB
        _atom_site.id
        _atom_site.type_symbol
        _atom_site.label_atom_id
        _atom_site.label_comp_id
        _atom_site.auth_asym_id
        _atom_site.auth_seq_id
        _atom_site.Cartn_x
        _atom_site.Cartn_y
        _atom_site.Cartn_z
        _atom_site.pdbx_PDB_model_num
        ATOM 1 C CA ALA A 1 0.0 0.0 0.0 1
        ATOM 1 C CA ALA A 1 1.0 2.0 3.0 2
        CIF

      models = Chem::CIF.read_all(IO::Memory.new(cif))
      models.size.should eq 2
      models[0].atoms[0].pos.should eq vec3(0, 0, 0)
      models[1].atoms[0].pos.should eq vec3(1, 2, 3)
    end

    it "reads multiple data_ blocks, skipping blocks without atoms" do
      cif = <<-CIF
        data_EMPTY
        _entry.id EMPTY
        data_A1
        _chem_comp.id A1
        loop_
        _chem_comp_atom.atom_id
        _chem_comp_atom.type_symbol
        NA NA
        _struct.title 'Trailing item'
        data_B2
        _chem_comp.id B2
        loop_
        _chem_comp_atom.atom_id
        _chem_comp_atom.type_symbol
        CL CL
        CIF

      list = Chem::CIF.read_all(IO::Memory.new(cif))
      list.map(&.residues[0].name).should eq %w(A1 B2)
    end
  end
end
