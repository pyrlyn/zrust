//! The binary form of ZRMIR: what the shim hands `zrust-codegen` in a build, instead of JSON (`docs/ZRMIR.md`,
//! "Binary form"). The same data model and the same order of fields, without names or text: writing and reading it
//! costs a small fraction of JSON's. `src/zrmir/binary.zig` reads it.
//!
//! - `bool` and `u8`: one byte. A `Vec<u8>` is therefore a length and the bytes, as a string is.
//! - Other integers: LEB128, signed ones zigzag-encoded first. Floats: their bits, little-endian.
//! - Strings: the length in bytes (LEB128), then UTF-8.
//! - `Option`: a byte, 0 for none, 1 followed by the value.
//! - Sequences: the length, then the elements. Structs and tuples: the fields in order.
//! - Enum variants: a number, then the fields of a struct variant or the value of a newtype one. A module numbers the
//!   variants of an enum from 0 in the order it first uses them, and that first use is followed by the names of the
//!   enum and of the variant (two strings). A name is therefore written once for a module, and the reader does not
//!   depend on the order in which the variants are declared here.

use std::fmt;

use rustc_data_structures::fx::FxHashMap;
use serde::ser::{self, Serialize};

/// What a binary ZRMIR stream starts with, before the module.
pub const MAGIC: &[u8] = b"ZRMIRBIN";

/// Bits of a LEB128 byte that carry the value, and the one that says another byte follows.
const LEB_PAYLOAD_BITS: u32 = 7;
const LEB_PAYLOAD_MASK: u128 = 0x7f;
const LEB_CONTINUE: u8 = 0x80;
/// The sign bit of an `i128`, which zigzag encoding moves to bit 0.
const ZIGZAG_SIGN_SHIFT: u32 = 127;
const OPTION_NONE: u8 = 0;
const OPTION_SOME: u8 = 1;

/// The module, magic first.
pub fn to_vec<T: Serialize>(value: &T) -> Result<Vec<u8>, Error> {
    let mut out = Writer { out: MAGIC.to_vec(), numbers: FxHashMap::default(), used: FxHashMap::default() };
    value.serialize(&mut out)?;
    Ok(out.out)
}

#[derive(Debug)]
pub struct Error(String);

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for Error {}

impl ser::Error for Error {
    fn custom<T: fmt::Display>(message: T) -> Self {
        Error(message.to_string())
    }
}

struct Writer {
    out: Vec<u8>,
    /// The number of every variant the module has used so far, by the names of its enum and of the variant. By name
    /// and not by address: nothing promises that a literal has one address throughout the shim.
    numbers: FxHashMap<(&'static str, &'static str), u32>,
    /// By the name of an enum: how many of its variants have a number, which is the number the next one takes.
    used: FxHashMap<&'static str, u32>,
}

impl Writer {
    fn unsigned(&mut self, mut value: u128) {
        loop {
            let byte = (value & LEB_PAYLOAD_MASK) as u8;
            value >>= LEB_PAYLOAD_BITS;
            if value == 0 {
                self.out.push(byte);
                return;
            }
            self.out.push(byte | LEB_CONTINUE);
        }
    }

    fn signed(&mut self, value: i128) {
        self.unsigned(((value << 1) ^ (value >> ZIGZAG_SIGN_SHIFT)) as u128);
    }

    fn bytes(&mut self, bytes: &[u8]) {
        self.unsigned(bytes.len() as u128);
        self.out.extend_from_slice(bytes);
    }

    /// A variant of the enum `name`: its number, and its names where the module first uses it.
    fn variant(&mut self, name: &'static str, variant: &'static str) {
        if let Some(&number) = self.numbers.get(&(name, variant)) {
            self.unsigned(number.into());
            return;
        }
        let used = self.used.entry(name).or_insert(0);
        let number = *used;
        *used += 1;
        self.numbers.insert((name, variant), number);
        self.unsigned(number.into());
        self.bytes(name.as_bytes());
        self.bytes(variant.as_bytes());
    }

    fn length(&mut self, len: Option<usize>) -> Result<(), Error> {
        let len = len.ok_or_else(|| Error("a sequence of unknown length".to_owned()))?;
        self.unsigned(len as u128);
        Ok(())
    }
}

impl<'a> ser::Serializer for &'a mut Writer {
    type Ok = ();
    type Error = Error;
    type SerializeSeq = Self;
    type SerializeTuple = Self;
    type SerializeTupleStruct = Self;
    type SerializeTupleVariant = Self;
    type SerializeMap = ser::Impossible<(), Error>;
    type SerializeStruct = Self;
    type SerializeStructVariant = Self;

    fn serialize_bool(self, v: bool) -> Result<(), Error> {
        self.out.push(v as u8);
        Ok(())
    }
    fn serialize_i8(self, v: i8) -> Result<(), Error> {
        self.signed(v.into());
        Ok(())
    }
    fn serialize_i16(self, v: i16) -> Result<(), Error> {
        self.signed(v.into());
        Ok(())
    }
    fn serialize_i32(self, v: i32) -> Result<(), Error> {
        self.signed(v.into());
        Ok(())
    }
    fn serialize_i64(self, v: i64) -> Result<(), Error> {
        self.signed(v.into());
        Ok(())
    }
    fn serialize_i128(self, v: i128) -> Result<(), Error> {
        self.signed(v);
        Ok(())
    }
    fn serialize_u8(self, v: u8) -> Result<(), Error> {
        self.out.push(v);
        Ok(())
    }
    fn serialize_u16(self, v: u16) -> Result<(), Error> {
        self.unsigned(v.into());
        Ok(())
    }
    fn serialize_u32(self, v: u32) -> Result<(), Error> {
        self.unsigned(v.into());
        Ok(())
    }
    fn serialize_u64(self, v: u64) -> Result<(), Error> {
        self.unsigned(v.into());
        Ok(())
    }
    fn serialize_u128(self, v: u128) -> Result<(), Error> {
        self.unsigned(v);
        Ok(())
    }
    fn serialize_f32(self, v: f32) -> Result<(), Error> {
        self.out.extend_from_slice(&v.to_bits().to_le_bytes());
        Ok(())
    }
    fn serialize_f64(self, v: f64) -> Result<(), Error> {
        self.out.extend_from_slice(&v.to_bits().to_le_bytes());
        Ok(())
    }
    fn serialize_char(self, v: char) -> Result<(), Error> {
        self.serialize_str(v.encode_utf8(&mut [0; 4]))
    }
    fn serialize_str(self, v: &str) -> Result<(), Error> {
        self.bytes(v.as_bytes());
        Ok(())
    }
    fn serialize_bytes(self, v: &[u8]) -> Result<(), Error> {
        self.bytes(v);
        Ok(())
    }
    fn serialize_none(self) -> Result<(), Error> {
        self.out.push(OPTION_NONE);
        Ok(())
    }
    fn serialize_some<T: ?Sized + Serialize>(self, value: &T) -> Result<(), Error> {
        self.out.push(OPTION_SOME);
        value.serialize(self)
    }
    fn serialize_unit(self) -> Result<(), Error> {
        Ok(())
    }
    fn serialize_unit_struct(self, _name: &'static str) -> Result<(), Error> {
        Ok(())
    }
    fn serialize_unit_variant(self, name: &'static str, _index: u32, variant: &'static str) -> Result<(), Error> {
        self.variant(name, variant);
        Ok(())
    }
    fn serialize_newtype_struct<T: ?Sized + Serialize>(self, _name: &'static str, value: &T) -> Result<(), Error> {
        value.serialize(self)
    }
    fn serialize_newtype_variant<T: ?Sized + Serialize>(
        self,
        name: &'static str,
        _index: u32,
        variant: &'static str,
        value: &T,
    ) -> Result<(), Error> {
        self.variant(name, variant);
        value.serialize(self)
    }
    fn serialize_seq(self, len: Option<usize>) -> Result<Self, Error> {
        self.length(len)?;
        Ok(self)
    }
    fn serialize_tuple(self, _len: usize) -> Result<Self, Error> {
        Ok(self)
    }
    fn serialize_tuple_struct(self, _name: &'static str, _len: usize) -> Result<Self, Error> {
        Ok(self)
    }
    fn serialize_tuple_variant(
        self,
        name: &'static str,
        _index: u32,
        variant: &'static str,
        _len: usize,
    ) -> Result<Self, Error> {
        self.variant(name, variant);
        Ok(self)
    }
    fn serialize_map(self, _len: Option<usize>) -> Result<Self::SerializeMap, Error> {
        Err(Error("ZRMIR has no maps".to_owned()))
    }
    fn serialize_struct(self, _name: &'static str, _len: usize) -> Result<Self, Error> {
        Ok(self)
    }
    fn serialize_struct_variant(
        self,
        name: &'static str,
        _index: u32,
        variant: &'static str,
        _len: usize,
    ) -> Result<Self, Error> {
        self.variant(name, variant);
        Ok(self)
    }
    fn is_human_readable(&self) -> bool {
        false
    }
}

impl<'a> ser::SerializeSeq for &'a mut Writer {
    type Ok = ();
    type Error = Error;
    fn serialize_element<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), Error> {
        value.serialize(&mut **self)
    }
    fn end(self) -> Result<(), Error> {
        Ok(())
    }
}

impl<'a> ser::SerializeTuple for &'a mut Writer {
    type Ok = ();
    type Error = Error;
    fn serialize_element<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), Error> {
        value.serialize(&mut **self)
    }
    fn end(self) -> Result<(), Error> {
        Ok(())
    }
}

impl<'a> ser::SerializeTupleStruct for &'a mut Writer {
    type Ok = ();
    type Error = Error;
    fn serialize_field<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), Error> {
        value.serialize(&mut **self)
    }
    fn end(self) -> Result<(), Error> {
        Ok(())
    }
}

impl<'a> ser::SerializeTupleVariant for &'a mut Writer {
    type Ok = ();
    type Error = Error;
    fn serialize_field<T: ?Sized + Serialize>(&mut self, value: &T) -> Result<(), Error> {
        value.serialize(&mut **self)
    }
    fn end(self) -> Result<(), Error> {
        Ok(())
    }
}

impl<'a> ser::SerializeStruct for &'a mut Writer {
    type Ok = ();
    type Error = Error;
    fn serialize_field<T: ?Sized + Serialize>(&mut self, _key: &'static str, value: &T) -> Result<(), Error> {
        value.serialize(&mut **self)
    }
    fn end(self) -> Result<(), Error> {
        Ok(())
    }
}

impl<'a> ser::SerializeStructVariant for &'a mut Writer {
    type Ok = ();
    type Error = Error;
    fn serialize_field<T: ?Sized + Serialize>(&mut self, _key: &'static str, value: &T) -> Result<(), Error> {
        value.serialize(&mut **self)
    }
    fn end(self) -> Result<(), Error> {
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    // The derive as well as the trait, which is all the parent module needs.
    use serde::Serialize;

    use super::*;

    fn body<T: Serialize>(value: &T) -> Vec<u8> {
        to_vec(value).unwrap()[MAGIC.len()..].to_vec()
    }

    #[test]
    fn integers() {
        assert_eq!(body(&0u32), [0]);
        assert_eq!(body(&127u32), [0x7f]);
        assert_eq!(body(&128u32), [0x80, 1]);
        assert_eq!(body(&-1i64), [1]);
        assert_eq!(body(&1i64), [2]);
        assert_eq!(body(&200u8), [200]);
        assert_eq!(body(&u128::MAX).len(), 19);
    }

    #[test]
    fn strings_and_bytes_agree() {
        assert_eq!(body(&"ab"), [2, b'a', b'b']);
        assert_eq!(body(&vec![b'a', b'b']), [2, b'a', b'b']);
        assert_eq!(body(&Some(true)), [1, 1]);
        assert_eq!(body(&None::<bool>), [0]);
    }

    #[derive(Serialize)]
    #[serde(rename_all = "snake_case")]
    enum Shape {
        Dot,
        Line { len: u8 },
        Wide(u8),
    }

    #[derive(Serialize)]
    #[serde(rename_all = "snake_case")]
    enum Ink {
        Red,
        Dot,
    }

    #[test]
    fn a_variant_is_named_where_it_is_first_used() {
        // Numbered in the order of use, not of declaration: `wide` is 0 here.
        let shapes = [Shape::Wide(7), Shape::Dot, Shape::Wide(8), Shape::Line { len: 9 }, Shape::Dot];
        let mut expected = vec![shapes.len() as u8];
        expected.extend_from_slice(b"\x00\x05Shape\x04wide\x07");
        expected.extend_from_slice(b"\x01\x05Shape\x03dot");
        expected.extend_from_slice(b"\x00\x08");
        expected.extend_from_slice(b"\x02\x05Shape\x04line\x09");
        expected.extend_from_slice(b"\x01");
        assert_eq!(body(&shapes.as_slice()), expected);
    }

    #[test]
    fn every_enum_numbers_its_own_variants() {
        // `dot` of `Ink` is not `dot` of `Shape`: it has a number and a name of its own.
        let mixed = (Shape::Dot, Ink::Dot, Ink::Red, Shape::Dot, Ink::Dot);
        let mut expected = b"\x00\x05Shape\x03dot".to_vec();
        expected.extend_from_slice(b"\x00\x03Ink\x03dot");
        expected.extend_from_slice(b"\x01\x03Ink\x03red");
        expected.extend_from_slice(b"\x00\x00");
        assert_eq!(body(&mixed), expected);
    }

    #[test]
    fn numbers_start_again_in_the_next_module() {
        assert_eq!(body(&Shape::Dot), body(&Shape::Dot));
        assert_eq!(body(&Shape::Dot), b"\x00\x05Shape\x03dot");
    }
}
