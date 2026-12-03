//! The object files a crate's earlier compilations left in its output directory.
//!
//! Under `-C incremental` rustc gives the objects of a compilation a suffix of that compilation, so that it never
//! writes over a file the incremental directory names too. Where the objects of a linked crate stay beside it for
//! their debug information, every compilation therefore leaves the objects of the one before it in place. Nothing
//! reads them: the linked file names only the objects it was linked from. This module tells such files by their
//! names and removes them. A name of no form it knows is left alone, whatever it starts and ends with.

use std::collections::HashSet;
use std::ffi::OsString;
use std::path::{Path, PathBuf};

use rustc_data_structures::base_n::{CASE_INSENSITIVE, ToBaseN};

/// What ends the name of a codegen unit's object file: rustc's mark of a unit and the extension of an object.
const OBJECT_ENDING: &str = ".rcgu.o";
/// What rustc puts between the crate's id and the number of a unit, in a compilation without incremental data.
const NUMBERED_UNIT: &str = "-cgu.";
/// The fewest digits rustc writes a crate's id with (`{:08x}` in its `CodegenUnitNameBuilder`), and the most a
/// 64-bit id has.
const MIN_CRATE_ID_DIGITS: usize = 8;
const BITS_OF_A_HEX_DIGIT: u32 = 4;
const MAX_CRATE_ID_DIGITS: usize = (u64::BITS / BITS_OF_A_HEX_DIGIT) as usize;

/// What `remove` did.
#[derive(Debug, Default)]
pub struct Removed {
    pub count: usize,
    /// The first file that could not be removed, and why.
    pub failure: Option<(PathBuf, std::io::Error)>,
}

/// The directory and the stem of a compilation's objects, from the path rustc gives the object of `unit`:
/// `<directory>/<stem>.<unit>.rcgu.o`, with `.<suffix of the compilation>` after the unit under `-C incremental`.
/// `None` for a path of any other form, such as the one rustc makes of a name too long for a file.
pub fn stem_of<'a>(object: &'a Path, unit: &str) -> Option<(&'a Path, &'a str)> {
    let name = object.file_name()?.to_str()?.strip_suffix(OBJECT_ENDING)?;
    let named = match name.strip_suffix(unit) {
        Some(rest) => rest,
        None => {
            let (rest, suffix) = name.rsplit_once('.')?;
            if !is_compilation_suffix(suffix) {
                return None;
            }
            rest.strip_suffix(unit)?
        }
    };
    let stem = named.strip_suffix('.').filter(|stem| !stem.is_empty())?;
    Some((object.parent()?, stem))
}

/// Removes from `directory` the files that are objects of a compilation of `crate_name` under `stem` and are not
/// among `current`, the names of the objects of the compilation that has just been linked. `helpers` is the unit
/// this backend adds to those of rustc.
pub fn remove(directory: &Path, stem: &str, crate_name: &str, helpers: &str, current: &HashSet<OsString>) -> std::io::Result<Removed> {
    let mut removed = Removed::default();
    for entry in std::fs::read_dir(directory)? {
        let entry = entry?;
        let name = entry.file_name();
        if current.contains(&name) || !name.to_str().is_some_and(|name| is_object_of(name, stem, crate_name, helpers)) {
            continue;
        }
        // Not a directory, and not a link either: what a link names is not this crate's to judge.
        if !entry.file_type()?.is_file() {
            continue;
        }
        match std::fs::remove_file(entry.path()) {
            Ok(()) => removed.count += 1,
            // Somebody else removed it first, which is what was wanted.
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => removed.failure = removed.failure.or(Some((entry.path(), error))),
        }
    }
    Ok(removed)
}

/// Whether `name` is what rustc calls the object of a unit of `crate_name` whose output has the stem `stem`.
fn is_object_of(name: &str, stem: &str, crate_name: &str, helpers: &str) -> bool {
    let unit = name.strip_prefix(stem).and_then(|rest| rest.strip_prefix('.')).and_then(|rest| rest.strip_suffix(OBJECT_ENDING));
    unit.is_some_and(|unit| unit == helpers || is_numbered_unit(unit, crate_name) || is_incremental_unit(unit, helpers))
}

/// A unit of a compilation without incremental data: `<crate>.<crate id>-cgu.<number>`.
fn is_numbered_unit(unit: &str, crate_name: &str) -> bool {
    let Some(rest) = unit.strip_prefix(crate_name).and_then(|rest| rest.strip_prefix('.')) else { return false };
    let Some((id, number)) = rest.split_once(NUMBERED_UNIT) else { return false };
    let is_hex = |byte: u8| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte);
    (MIN_CRATE_ID_DIGITS..=MAX_CRATE_ID_DIGITS).contains(&id.len())
        && id.bytes().all(is_hex)
        && !number.is_empty()
        && number.bytes().all(|byte| byte.is_ascii_digit())
}

/// A unit of a compilation under `-C incremental`: the hash rustc names the unit by, or the helpers unit, and the
/// suffix of the compilation.
fn is_incremental_unit(unit: &str, helpers: &str) -> bool {
    let Some((name, suffix)) = unit.rsplit_once('.') else { return false };
    is_compilation_suffix(suffix) && (name == helpers || is_base_36(name, u128::MAX.to_base_fixed_len(CASE_INSENSITIVE).len()))
}

/// The suffix rustc makes for a compilation: 32 random bits in base 36, at their full length.
fn is_compilation_suffix(text: &str) -> bool {
    is_base_36(text, u32::MAX.to_base_fixed_len(CASE_INSENSITIVE).len())
}

/// Whether `text` is `length` digits of rustc's base 36, which has no capital letters.
fn is_base_36(text: &str, length: usize) -> bool {
    text.len() == length && text.bytes().all(|byte| byte.is_ascii_digit() || byte.is_ascii_lowercase())
}

#[cfg(test)]
mod tests {
    use super::*;

    const HELPERS: &str = "zrust_atomics";
    const HASHED: &str = "acpu702ax74fdyvz5szig29fq";
    const OTHER_HASHED: &str = "3b0xwdqqmjx2dlz5fp26uppjv";
    const SUFFIX: &str = "13v6fpm";
    const OTHER_SUFFIX: &str = "0zk41qa";

    fn is_stale(name: &str) -> bool {
        is_object_of(name, "app-99afb39cbace4093", "app", HELPERS)
    }

    #[test]
    fn knows_the_objects_of_a_compilation_without_incremental_data() {
        assert!(is_stale("app-99afb39cbace4093.app.a026c0ebedc03016-cgu.0.rcgu.o"));
        assert!(is_stale("app-99afb39cbace4093.app.a026c0ebedc03016-cgu.15.rcgu.o"));
        assert!(is_stale("app-99afb39cbace4093.app.0026c0eb-cgu.0.rcgu.o"));
        assert!(is_stale("app-99afb39cbace4093.zrust_atomics.rcgu.o"));
    }

    #[test]
    fn knows_the_objects_of_an_incremental_compilation() {
        assert!(is_stale(&format!("app-99afb39cbace4093.{HASHED}.{SUFFIX}.rcgu.o")));
        assert!(is_stale(&format!("app-99afb39cbace4093.{HELPERS}.{SUFFIX}.rcgu.o")));
    }

    #[test]
    fn leaves_every_other_name_alone() {
        // Another crate's output, and one whose stem only starts like this one's.
        assert!(!is_stale("dep-99afb39cbace4093.dep.a026c0ebedc03016-cgu.0.rcgu.o"));
        assert!(!is_stale(&format!("app-99afb39cbace40930.{HASHED}.{SUFFIX}.rcgu.o")));
        assert!(!is_stale(&format!("app-99afb39cbace4093.v2.{HASHED}.{SUFFIX}.rcgu.o")));
        assert!(!is_stale("app-99afb39cbace4093.v2.app.a026c0ebedc03016-cgu.0.rcgu.o"));
        // Units of a crate with another name, an id that is none, a unit without a number.
        assert!(!is_stale("app-99afb39cbace4093.dep.a026c0ebedc03016-cgu.0.rcgu.o"));
        assert!(!is_stale("app-99afb39cbace4093.app.a026c0e-cgu.0.rcgu.o"));
        assert!(!is_stale("app-99afb39cbace4093.app.A026C0EBEDC03016-cgu.0.rcgu.o"));
        assert!(!is_stale("app-99afb39cbace4093.app.a026c0ebedc03016a-cgu.0.rcgu.o"));
        assert!(!is_stale("app-99afb39cbace4093.app.a026c0ebedc03016-cgu..rcgu.o"));
        assert!(!is_stale("app-99afb39cbace4093.app.a026c0ebedc03016-cgu.x.rcgu.o"));
        // A hash or a suffix of another length, a hash without a suffix, names rustc writes for people.
        assert!(!is_stale(&format!("app-99afb39cbace4093.{HASHED}0.{SUFFIX}.rcgu.o")));
        assert!(!is_stale(&format!("app-99afb39cbace4093.{HASHED}.{SUFFIX}0.rcgu.o")));
        assert!(!is_stale(&format!("app-99afb39cbace4093.{HASHED}.rcgu.o")));
        assert!(!is_stale(&format!("app-99afb39cbace4093.app.a026c0ebedc03016-main.{SUFFIX}.rcgu.o")));
        // Other files of the same compilation.
        assert!(!is_stale(&format!("app-99afb39cbace4093.{HASHED}.{SUFFIX}.rcgu.dwo")));
        assert!(!is_stale("app-99afb39cbace4093.d"));
        assert!(!is_stale("app-99afb39cbace4093"));
    }

    #[test]
    fn finds_the_stem_in_the_path_of_a_unit() {
        let plain = PathBuf::from("out/app-99afb39cbace4093.zrust_atomics.rcgu.o");
        assert_eq!(stem_of(&plain, HELPERS), Some((Path::new("out"), "app-99afb39cbace4093")));
        let incremental = PathBuf::from(format!("out/deep.{HELPERS}.{SUFFIX}.rcgu.o"));
        assert_eq!(stem_of(&incremental, HELPERS), Some((Path::new("out"), "deep")));
        // What rustc makes of a name that is too long, a suffix that is none, no stem, another unit.
        assert_eq!(stem_of(Path::new("out/5f3a9c0d1e2b4a67-atomics.rcgu.o"), HELPERS), None);
        assert_eq!(stem_of(Path::new("out/deep.zrust_atomics.13v6fp.rcgu.o"), HELPERS), None);
        assert_eq!(stem_of(Path::new("out/.zrust_atomics.rcgu.o"), HELPERS), None);
        assert_eq!(stem_of(Path::new("out/deep.other.rcgu.o"), HELPERS), None);
    }

    #[test]
    fn removes_the_objects_of_earlier_compilations_and_nothing_else() {
        let directory = std::env::temp_dir().join(format!("zrust-stale-objects-{}", std::process::id()));
        std::fs::create_dir_all(&directory).unwrap();
        let current = [format!("app.{HASHED}.{SUFFIX}.rcgu.o"), format!("app.{HELPERS}.{SUFFIX}.rcgu.o")];
        let stale = [
            format!("app.{HASHED}.{OTHER_SUFFIX}.rcgu.o"),
            format!("app.{OTHER_HASHED}.{OTHER_SUFFIX}.rcgu.o"),
            format!("app.{HELPERS}.{OTHER_SUFFIX}.rcgu.o"),
            "app.app.a026c0ebedc03016-cgu.0.rcgu.o".to_owned(),
            "app.zrust_atomics.rcgu.o".to_owned(),
        ];
        let foreign = [
            format!("apple.{HASHED}.{OTHER_SUFFIX}.rcgu.o"),
            format!("app.v2.{HASHED}.{OTHER_SUFFIX}.rcgu.o"),
            "app.dep.a026c0ebedc03016-cgu.0.rcgu.o".to_owned(),
            "app".to_owned(),
            "app.d".to_owned(),
        ];
        for name in current.iter().chain(&stale).chain(&foreign) {
            std::fs::write(directory.join(name), name).unwrap();
        }
        // A directory with the name of an object is not one.
        let nested = format!("app.{OTHER_HASHED}.{SUFFIX}.rcgu.o");
        std::fs::create_dir(directory.join(&nested)).unwrap();

        let names: HashSet<OsString> = current.iter().map(OsString::from).collect();
        let removed = remove(&directory, "app", "app", HELPERS, &names).unwrap();
        let mut left: Vec<String> =
            std::fs::read_dir(&directory).unwrap().map(|entry| entry.unwrap().file_name().into_string().unwrap()).collect();
        left.sort();
        let mut expected: Vec<String> = current.iter().chain(&foreign).cloned().chain([nested]).collect();
        expected.sort();
        std::fs::remove_dir_all(&directory).unwrap();

        assert_eq!(removed.count, stale.len());
        assert!(removed.failure.is_none());
        assert_eq!(left, expected);
    }

    #[test]
    fn says_that_the_directory_cannot_be_read() {
        let missing = std::env::temp_dir().join(format!("zrust-stale-objects-missing-{}", std::process::id()));
        assert!(remove(&missing, "app", "app", HELPERS, &HashSet::new()).is_err());
    }
}
