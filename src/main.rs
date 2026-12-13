#![forbid(unsafe_code)]

use std::env;
use std::error::Error;
use std::fs::File;
use std::io::{self, BufReader, BufWriter, Read, Seek, Write};
use std::path::Path;
use std::process::ExitCode;

use sevenz_rust2::{Archive as SevenZArchive, BlockDecoder, EncoderMethod, Password};
use tempfile::NamedTempFile;
use zip::{CompressionMethod, ZipArchive};

const MAX_ARCHIVE_BYTES: u64 = 128 * 1024 * 1024;
const MAX_ENTRY_BYTES: u64 = 64 * 1024 * 1024;
const MAX_SEVEN_Z_BLOCK_BYTES: u64 = 512 * 1024 * 1024;
const MAX_SEVEN_Z_MEMORY_KIB: usize = 256 * 1024;
const SEVEN_Z_SIGNATURE: [u8; 6] = *b"7z\xBC\xAF\x27\x1C";

enum Archive {
    Zip(ZipArchive<BufReader<File>>),
    SevenZ {
        archive: Box<SevenZArchive>,
        source: BufReader<File>,
    },
}

fn open_archive(path: &Path) -> Result<Archive, Box<dyn Error>> {
    let mut file = File::open(path)?;
    let metadata = file.metadata()?;
    if !metadata.is_file() || metadata.len() > MAX_ARCHIVE_BYTES {
        return Err("input must be a regular archive file up to 128 MiB".into());
    }
    let mut signature = [0; SEVEN_Z_SIGNATURE.len()];
    file.read_exact(&mut signature)?;
    file.rewind()?;
    let mut reader = BufReader::new(file);
    if signature == SEVEN_Z_SIGNATURE {
        let archive = SevenZArchive::read_with_memory_limit(
            &mut reader,
            &Password::empty(),
            MAX_SEVEN_Z_MEMORY_KIB,
        )?;
        Ok(Archive::SevenZ {
            archive: Box::new(archive),
            source: reader,
        })
    } else {
        Ok(Archive::Zip(ZipArchive::new(reader)?))
    }
}

fn list(path: &Path) -> Result<(), Box<dyn Error>> {
    let mut out = BufWriter::new(io::stdout().lock());
    match open_archive(path)? {
        Archive::Zip(archive) => {
            for index in 0..archive.len() {
                let entry = archive.by_index_data(index)?;
                writeln!(
                    out,
                    "{}\t{:?}\t{:?}",
                    entry.size(),
                    entry.compression(),
                    entry.name()?
                )?;
            }
        }
        Archive::SevenZ { archive, .. } => {
            for (index, entry) in archive.files.iter().enumerate() {
                write!(out, "{}\t", entry.size())?;
                if entry.has_stream() {
                    let (_, block) = seven_z_block(&archive, index)?;
                    for (position, coder) in block.coders.iter().enumerate() {
                        if position > 0 {
                            out.write_all(b"+")?;
                        }
                        let name = EncoderMethod::by_id(coder.encoder_method_id())
                            .map_or("Unknown", |method| method.name());
                        out.write_all(name.as_bytes())?;
                    }
                } else {
                    out.write_all(b"-")?;
                }
                writeln!(out, "\t{:?}", entry.name())?;
            }
        }
    }
    out.flush()?;
    Ok(())
}

fn extract(path: &Path, name: &str, output: &Path) -> Result<(), Box<dyn Error>> {
    let mut archive = match open_archive(path)? {
        Archive::Zip(archive) => archive,
        Archive::SevenZ {
            archive,
            mut source,
        } => {
            return extract_seven_z(&archive, &mut source, name, output);
        }
    };
    if archive.has_duplicate_names() {
        return Err("ZIP contains duplicate entry names".into());
    }

    let entry = archive.by_name(name)?;
    if !entry.is_file() {
        return Err("entry must be a regular file".into());
    }
    if !matches!(
        entry.compression(),
        CompressionMethod::Stored | CompressionMethod::Deflated
    ) {
        return Err("only Store and Deflate entries are supported".into());
    }
    let size = entry.size();
    write_entry(size, output, |file| Ok(copy_entry(entry, size, file)?))
}

fn seven_z_block(
    archive: &SevenZArchive,
    index: usize,
) -> Result<(usize, &sevenz_rust2::Block), Box<dyn Error>> {
    archive
        .stream_map
        .file_block_index
        .get(index)
        .and_then(|block| *block)
        .and_then(|index| archive.blocks.get(index).map(|block| (index, block)))
        .ok_or_else(|| "7z entry has no compression block".into())
}

fn extract_seven_z(
    archive: &SevenZArchive,
    source: &mut BufReader<File>,
    name: &str,
    output: &Path,
) -> Result<(), Box<dyn Error>> {
    let mut matching = archive
        .files
        .iter()
        .enumerate()
        .filter(|(_, file)| file.name() == name);
    let (index, entry) = matching.next().ok_or("7z entry not found")?;
    if matching.next().is_some() {
        return Err("7z contains duplicate entries with this name".into());
    }
    let attributes = entry.windows_attributes();
    // 7z can store the Unix file type in the high bits of its Windows attributes field.
    let reparse_point = attributes & 0x0400 != 0;
    let special_unix_file = attributes & 0x8000 != 0 && attributes >> 28 != 0x8;
    if entry.is_directory() || entry.is_anti_item() || reparse_point || special_unix_file {
        return Err("entry must be a regular file".into());
    }
    let size = entry.size();
    if archive.is_file_encrypted(index) {
        return Err("encrypted 7z entries are unsupported".into());
    }
    if !entry.has_stream() {
        return write_entry(size, output, |file| {
            Ok(copy_entry(io::empty(), size, file)?)
        });
    }
    let (block_index, block) = seven_z_block(archive, index)?;
    if block.get_unpack_size() > MAX_SEVEN_Z_BLOCK_BYTES {
        return Err("7z compression block exceeds the 512 MiB decode limit".into());
    }
    write_entry(size, output, |file| {
        let mut found = false;
        BlockDecoder::new(1, block_index, archive, &Password::empty(), source).for_each_entries(
            &mut |entry, reader| {
                if entry.name() != name {
                    return Ok(true);
                }
                copy_entry(reader, size, file)?;
                found = true;
                Ok(false)
            },
        )?;
        if !found {
            return Err("7z entry missing from its compression block".into());
        }
        Ok(())
    })
}

fn copy_entry(entry: impl Read, size: u64, file: &mut File) -> io::Result<()> {
    let mut writer = BufWriter::with_capacity(128 * 1024, file);
    // Leave space for a read through EOF so the decoder can finish integrity checks.
    let bytes = io::copy(&mut entry.take(size + 1), &mut writer)?;
    if bytes != size {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("entry declared {size} bytes but produced {bytes}"),
        ));
    }
    writer.flush()
}

fn write_entry(
    size: u64,
    output: &Path,
    write: impl FnOnce(&mut File) -> Result<(), Box<dyn Error>>,
) -> Result<(), Box<dyn Error>> {
    if size > MAX_ENTRY_BYTES {
        return Err("entry exceeds the 64 MiB output limit".into());
    }
    let directory = output
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let mut staged = NamedTempFile::new_in(directory)?;
    write(staged.as_file_mut())?;
    staged.as_file().sync_all()?;
    staged.persist_noclobber(output)?;
    Ok(())
}

fn main() -> ExitCode {
    let args: Vec<_> = env::args_os().skip(1).collect();
    let result = match args.as_slice() {
        [command, archive] if command == "list" => list(Path::new(archive)),
        [command, archive, entry, output] if command == "extract" => match entry.to_str() {
            Some(name) => extract(Path::new(archive), name, Path::new(output)),
            None => Err("entry name must be valid Unicode".into()),
        },
        _ => {
            eprintln!(
                "Usage: archive-lab list <archive> | archive-lab extract <archive> <entry> <output>"
            );
            return ExitCode::from(2);
        }
    };
    if let Err(error) = result {
        eprintln!("archive-lab: {error}");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}
