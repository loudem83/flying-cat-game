# Flying Cat

A French learning game: 15 swipe cards fill the fuel tank, then a cat flies from London to Paris, and on to Madrid.

- `index.html`: the whole game, the parents' space (`#parent`) and the sync between phones.
- `supabase/001_families.sql`: the database. The tables are not exposed; everything goes through functions.
- Hosted with GitHub Pages from the `main` branch.

The key in `index.html` is Supabase's public key. No personal data belongs in this repository.
A child's private link (`#j=…`) opens that child's game: never commit one.
