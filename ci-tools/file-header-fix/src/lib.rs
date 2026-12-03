// Licensed under the Apache-2.0 license

//! Library to check and fix license headers.
//!
//! See [REQUIRED_TEXT] and [EXTENSIONS] for predefined license header
//! and supported extensions.

use std::{
    fs::File,
    io::{BufRead, BufReader, Error},
    path::{Path, PathBuf},
};

use anyhow::{anyhow, Result};
use git2::Repository;

/// Predefined license header
pub const REQUIRED_TEXT: &str = "Licensed under the Apache-2.0 license";
/// Supported extensions
pub const EXTENSIONS: &[&str] = &[
    "rs", "h", "c", "cpp", "cc", "toml", "sh", "py", "ld", "go", "nix",
];

/// Return a vector of all submodule paths (absolute)
///
/// Uses to collect all submodule paths and constructs
/// absolute paths for them.
///
/// _Note:_ Paths might not exist. Use `canonicalize()` to check
/// for their existence.
pub fn submodule_paths(repo: &Repository) -> Result<Vec<PathBuf>> {
    let work_dir = repo.workdir().ok_or(anyhow!(
        "Could not get git working directory (bare repository?)"
    ))?;
    repo.submodules()?
        .iter()
        .map(|s| Ok(work_dir.join(s.path())))
        .collect()
}

fn add_path(path: &Path) -> impl Fn(Error) -> Error + Copy + '_ {
    move |e: Error| Error::new(e.kind(), format!("{path:?}: {e}"))
}

fn check_file_contents(path: &Path, contents: impl BufRead) -> Result<(), Error> {
    const N: usize = 3;
    let wrap_err = add_path(path);

    for line in contents.lines().take(N) {
        if line.map_err(wrap_err)?.contains(REQUIRED_TEXT) {
            return Ok(());
        }
    }
    Err(Error::other(format!(
        "File {path:?} doesn't contain {REQUIRED_TEXT:?} in the first {N} lines"
    )))
}

/// Check the predefined license header to a file under `path`.
pub fn check_file(path: &Path) -> Result<(), Error> {
    let wrap_err = add_path(path);
    check_file_contents(path, BufReader::new(File::open(path).map_err(wrap_err)?))
}

/// Add the predefined license header to a file under `path`.
pub fn fix_file(path: &Path) -> Result<(), Error> {
    let wrap_err = add_path(path);

    let mut contents = Vec::from(match path.extension().and_then(|s| s.to_str()) {
        Some("rs" | "h" | "c" | "cpp" | "cc" | "go") => format!("// {REQUIRED_TEXT}\n"),
        Some("toml" | "sh" | "py" | "nix") => format!("# {REQUIRED_TEXT}\n"),
        Some("ld") => format!("/* {REQUIRED_TEXT} */\n"),
        other => {
            return Err(std::io::Error::other(format!(
                "Unknown extension {other:?}"
            )))
        }
    });
    let mut prev_contents = std::fs::read(path).map_err(wrap_err)?;
    if prev_contents.first() != Some(&b'\n') {
        contents.push(b'\n');
    }
    contents.append(&mut prev_contents);
    std::fs::write(path, contents)?;
    Ok(())
}

/// Find files to check / fix.
///
/// [libgit2](https://docs.rs/git2) can be used to exclude files that Git would
/// also ignore (`.gitignore` and `.git/info/exclude`).
///
/// This function calls itself recursively.
/// Make sure that all paths to `ignore` are absolute canonical paths.
/// Git submodule folders are not ignored if not included in the `ignore` list.
///
/// # Arguments:
/// - `dir`: path to start from
/// - `result`: Vec to store paths to selected files
/// - `repo`: Git repository (to ignore paths also ignored by git)
/// - `ignore`: Additional (canonical) paths to ignore
pub fn find_files(
    dir: &Path,
    result: &mut Vec<PathBuf>,
    repo: Option<&Repository>,
    ignore: &[PathBuf],
) -> Result<()> {
    let wrap_err = add_path(dir);

    for file in std::fs::read_dir(dir).map_err(wrap_err)? {
        let file = file.map_err(wrap_err)?;
        let file_path = &file.path();
        let wrap_err = add_path(file_path);
        let abs_file_path = file_path.canonicalize().map_err(wrap_err)?;
        let file_type = file.file_type().map_err(wrap_err)?;

        if let Some(r) = repo {
            if r.is_path_ignored(&abs_file_path)? {
                continue;
            }
        }

        if ignore.iter().any(|p| p == &abs_file_path) {
            continue;
        }

        if file_type.is_dir() {
            find_files(file_path, result, repo, ignore)?;
        }

        if let Some(Some(extension)) = file.path().extension().map(|s| s.to_str()) {
            if file_type.is_file() && EXTENSIONS.contains(&extension) {
                result.push(file_path.into());
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod test {
    use crate::*;
    use std::io::ErrorKind;

    #[test]
    fn test_check_success() {
        check_file_contents(
            Path::new("foo/bar.rs"),
            "# Licensed under the Apache-2.0 license".as_bytes(),
        )
        .unwrap();
        check_file_contents(
            Path::new("foo/bar.rs"),
            "/*\n * Licensed under the Apache-2.0 license\n */".as_bytes(),
        )
        .unwrap();
    }

    #[test]
    fn test_check_failures() {
        assert_eq!(
            check_file_contents(Path::new("foo/bar.rs"), "int main()\n {\n // foobar\n".as_bytes()).unwrap_err().to_string(),
             "File \"foo/bar.rs\" doesn't contain \"Licensed under the Apache-2.0 license\" in the first 3 lines");

        assert_eq!(
            check_file_contents(Path::new("bar/foo.sh"), "".as_bytes()).unwrap_err().to_string(),
             "File \"bar/foo.sh\" doesn't contain \"Licensed under the Apache-2.0 license\" in the first 3 lines");

        let err = check_file_contents(Path::new("some/invalid_utf8_file"), [0x80].as_slice())
            .unwrap_err();
        assert_eq!(err.kind(), ErrorKind::InvalidData);
        assert!(err.to_string().contains("some/invalid_utf8_file"));
    }
}
