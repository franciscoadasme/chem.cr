require "file_utils"
require "../spec_helper"
require "../../src/chem/pdb/ccd"

private def with_fake_ccd_cache(&)
  dir = File.tempname("chem_ccd")
  Dir.mkdir_p(dir)
  File.copy(spec_file("ccd/components.cif"), File.join(dir, "components.cif"))
  previous = Chem::PDB::CCD.cache_dir
  Chem::PDB::CCD.cache_dir = dir
  begin
    yield dir
  ensure
    Chem::PDB::CCD.cache_dir = previous
    FileUtils.rm_rf(dir)
  end
end

describe Chem::PDB::CCD do
  it "reports loaded? after require" do
    Chem::PDB::CCD.loaded?.should be_true
  end

  it "builds an offset index from a local dictionary without downloading" do
    with_fake_ccd_cache do |dir|
      File.exists?(File.join(dir, "components.idx")).should be_false
      Chem::PDB::CCD.setup
      File.exists?(File.join(dir, "components.idx")).should be_true
      Chem::PDB::CCD.cached?.should be_true
      Chem::PDB::CCD.includes?("FX1").should be_true
      Chem::PDB::CCD.includes?("ION").should be_true
      Chem::PDB::CCD.includes?("NOPE").should be_false
    end
  end

  it "parses a multi-atom CCD component into a residue template" do
    with_fake_ccd_cache do
      Chem::PDB::CCD.setup
      res_t = Chem::PDB::CCD.fetch("FX1", download: false)
      res_t.names.should eq ["FX1"]
      res_t.atoms.map(&.name).should eq %w(C1 O1 H1 H2 H3 H4)
      res_t.bonds.size.should eq 5
      bond = res_t["C1", "O1"]?
      bond.should_not be_nil
      bond.not_nil!.order.single?.should be_true
    end
  end

  it "fetch uses the local dictionary without registering" do
    with_fake_ccd_cache do
      Chem::PDB::CCD.setup
      res_t = Chem::PDB::CCD.fetch("FX1")
      res_t.names.should eq ["FX1"]
      Chem::Templates::Registry.default["FX1"]?.should be_nil
    end
  end

  it "fetch with download: false raises on missing component" do
    with_fake_ccd_cache do
      Chem::PDB::CCD.setup
      expect_raises(Chem::Error, /Unknown CCD component/) do
        Chem::PDB::CCD.fetch("NOPE", download: false)
      end
    end
  end

  it "import with persist appends to the dictionary and index" do
    dir = File.tempname("chem_ccd_import")
    Dir.mkdir_p(dir)
    previous = Chem::PDB::CCD.cache_dir
    Chem::PDB::CCD.cache_dir = dir
    begin
      source = IO::Memory.new(File.read(spec_file("ccd/FX1.cif")))
      res_t = Chem::PDB::CCD.import("FX1", source, persist: true)
      res_t.names.should eq ["FX1"]
      Chem::PDB::CCD.cached?.should be_true
      Chem::PDB::CCD.includes?("FX1").should be_true
      Chem::PDB::CCD.fetch("FX1", download: false).names.should eq ["FX1"]

      ion = File.read(spec_file("ccd/components.cif")).split("data_ION")[1]
      Chem::PDB::CCD.import("ION", IO::Memory.new("data_ION#{ion}"), persist: true)
      Chem::PDB::CCD.includes?("ION").should be_true
      Chem::PDB::CCD.fetch("ION", download: false).atoms[0].name.should eq "NA"
    ensure
      Chem::PDB::CCD.cache_dir = previous
      FileUtils.rm_rf(dir)
    end
  end

  it "import with persist: false leaves the dictionary untouched" do
    dir = File.tempname("chem_ccd_mem")
    Dir.mkdir_p(dir)
    previous = Chem::PDB::CCD.cache_dir
    Chem::PDB::CCD.cache_dir = dir
    begin
      source = IO::Memory.new(File.read(spec_file("ccd/FX1.cif")))
      res_t = Chem::PDB::CCD.import("FX1", source, persist: false)
      res_t.names.should eq ["FX1"]
      Chem::PDB::CCD.cached?.should be_false
      Chem::PDB::CCD.includes?("FX1").should be_false
    ensure
      Chem::PDB::CCD.cache_dir = previous
      FileUtils.rm_rf(dir)
    end
  end

  it "parses a single-atom ion without bonds" do
    with_fake_ccd_cache do
      Chem::PDB::CCD.setup
      res_t = Chem::PDB::CCD.fetch("ION", download: false)
      res_t.atoms.size.should eq 1
      res_t.atoms[0].name.should eq "NA"
      res_t.atoms[0].formal_charge.should eq 1
      res_t.bonds.should be_empty
    end
  end

  it "registers missing HET templates into a local registry" do
    with_fake_ccd_cache do
      Chem::PDB::CCD.setup
      structure = Chem::Structure.build do
        residue "FX1" do
          atom "C1", vec3(0, 0, 0)
          atom "O1", vec3(1.43, 0, 0)
        end
        residue "ION" do
          atom "NA", vec3(5, 0, 0)
        end
        residue "MISSING" do
          atom "C1", vec3(10, 0, 0)
        end
      end
      registry = Chem::Templates::Registry.new
      Chem::PDB::CCD.register_missing_templates(structure, into: registry)
      registry["FX1"]?.should_not be_nil
      registry["ION"]?.should_not be_nil
      registry["MISSING"]?.should be_nil
    end
  end

  it "is a no-op when the cache is missing" do
    previous = Chem::PDB::CCD.cache_dir
    empty = File.tempname("chem_ccd_empty")
    Chem::PDB::CCD.cache_dir = empty
    begin
      Chem::PDB::CCD.cached?.should be_false
      structure = Chem::Structure.build do
        residue "FX1" do
          atom "C1", vec3(0, 0, 0)
          atom "O1", vec3(1.43, 0, 0)
        end
      end
      registry = Chem::Templates::Registry.new
      Chem::PDB::CCD.register_missing_templates(structure, into: registry)
      registry["FX1"]?.should be_nil
    ensure
      Chem::PDB::CCD.cache_dir = previous
    end
  end

  it "loads missing HET templates during PDB.read after setup" do
    with_fake_ccd_cache do
      Chem::PDB::CCD.setup
      structure = Chem::Structure.from_pdb(spec_file("ccd_fx1.pdb"))
      fx1 = structure.dig('A', 1)
      fx1.template.should_not be_nil
      fx1["C1"].bonded?(fx1["O1"]).should be_true
      fx1["C1"].bonds[fx1["O1"]].order.single?.should be_true
    end
  end
end
