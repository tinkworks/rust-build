//! ucache: a cache of cargo's build directory with one entry per build unit, stored by content.
//! See the README for the design, the measurements behind it and the limits.

pub mod engine;
pub mod index;
pub mod inputs;
pub mod layout;
pub mod meta;
pub mod pack;
pub mod par;
pub mod stats;
pub mod store;
