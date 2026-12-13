# Contributing to LazyOS

Thank you for your interest in contributing to LazyOS.

## Development Workflow

1. Discuss major features through GitHub Issues before implementation.
2. Create a separate branch from `main`.
3. Implement and test your changes.
4. Submit a pull request.
5. Obtain approval from the project maintainer before merging.

## Branch Naming

- `feature/` — New functionality
- `fix/` — Bug fixes
- `refactor/` — Internal improvements
- `docs/` — Documentation
- `test/` — Testing infrastructure

## Coding Standards

- Follow the existing Zig coding conventions.
- Use descriptive variable and function names.
- Document complex kernel behavior.
- Avoid unrelated changes within a single pull request.
- Document memory ownership and synchronization requirements.
- Discuss changes to the system call ABI before implementation.

## Testing

All changes must build successfully and should be tested in QEMU where applicable.

Pull requests should describe how the changes were tested.

## Architectural Decisions

Major changes to kernel architecture, system interfaces, and security models must be discussed with the project maintainer before implementation.

## Pull Requests

Include a description of the changes, their purpose, testing results, and any known limitations.

## AI Usage

AI tools may be used for code generation, but all contributions must be reviewed and approved by a human maintainer.

Try not to use AI for generating all of your code, but rather for generating small snippets of code, or for generating documentation and tests.
This is to ensure the quality of the codebase and to maintain a human understanding of the system along with the ability to learn.
