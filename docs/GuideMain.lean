import VersoManual
import Guide

open Verso.Genre Manual

def config : Config where
  emitTeX := false
  emitHtmlSingle := .no
  emitHtmlMulti := .immediately
  htmlDepth := 2

def main := manualMain (%doc Guide) (config := { config with })
